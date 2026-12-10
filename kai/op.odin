package kai

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "mirai:store"

// The operation log: every change to what a repository shows is an operation
// that points to its parent operations, the view after it and the changes it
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

Op_Kind :: enum u8 {Snapshot,New,Describe,Rewrite,Merge,Restore,Bookmark,Workspace,Undo,Prune}

OP_RETENTION :: i64(30*24*time.Hour) // ns of operations a prune keeps behind it
LOCAL_PREFIX :: "kai-local-" // + repository id: the refs of its workspaces, which no peer is served
OP_MERGES_PASSED :: 64 // merges of operation heads an undo in a workspace passes to find what it takes back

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

// A change one operation replaced by another revision, or abandoned (to zero).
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
    repo_names(r)
}

// A new repository in s with one workspace whose change is empty.
repo_create :: proc(r:^Repo,s:^store.Store,identity:Identity,workspace:Workspace_Id,drivers:[]Driver={},allocator:=context.allocator) -> (error:Error) {
    repo_init(r,s,random_id(Repo_Id),workspace,identity,drivers,allocator)
    defer if error!=.None {repo_close(r)}
    tx:=tx_begin(r) or_return
    empty:=tree_empty(s) or_return
    first:=change_create(&tx,nil,empty,"") or_return
    if _,e:=append(&tx.view.heads,first);e!=nil {return .Out_Of_Memory}
    if _,e:=append(&tx.view.workspaces,View_Workspace{workspace,first});e!=nil {return .Out_Of_Memory}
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
    view_destroy(&r.view)
    graph_destroy(&r.graph)
    delete(r.known)
    r^={}
}

// The working-copy change of this value's workspace.
repo_working :: proc(r:^Repo) -> Revision {return view_workspace(&r.view,r.workspace)}

// Moves to the newest operations of every workspace: one, or the merge of
// those written apart, which this value writes.
repo_refresh :: proc(r:^Repo) -> Error {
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
    mapping:map[Revision][]Revision, // what a rewritten or abandoned change's children move onto
    refs:[dynamic]store.Ref_Set,
}

tx_begin :: proc(r:^Repo) -> (tx:Tx,error:Error) {
    tx.r=r
    tx.view=view_clone(&r.view,context.temp_allocator) or_return
    tx.rewrites=make([dynamic]Rewrite,context.temp_allocator)
    tx.mapping=make(map[Revision][]Revision,context.temp_allocator)
    tx.refs=make([dynamic]store.Ref_Set,context.temp_allocator)
    return tx,.None
}

// Writes the view and the operation and points this workspace's ref at it,
// with the transaction's other refs: one commit of the store.
tx_commit :: proc(tx:^Tx,kind:Op_Kind,description:string,undone:=store.Hash{},parents:[]store.Hash=nil,genesis:=false,at:=i64(0)) -> Error {
    r:=tx.r
    tx_rebase_descendants(tx) or_return
    heads_enforce(tx) or_return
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

// A new change in the transaction: its revision.
change_create :: proc(tx:^Tx,parents:[]Revision,tree:store.Hash,description:string,id:=Change_Id{},created:=i64(0)) -> (revision:Revision,error:Error) {
    now:=time.now()._nsec
    c:=Change{id=id,tree=tree,author=tx.r.identity.key,created=created,written=now,parents=parents,description=description}
    if c.id==({}) {c.id=random_id(Change_Id)}
    if c.created==0 {c.created=now}
    revision=change_put(tx.r.s,&c,&tx.r.identity) or_return
    return
}

// Makes identity the author of c, which another key may have signed: that
// one stays among its coauthors, in the temp allocator.
change_sign_as :: proc(c:^Change,identity:^Identity) -> Error {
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
    for &b in tx.view.bookmarks {
        for &a in b.terms.adds {if a==from {a=to}}
        for &x in b.terms.removes {if x==from {x=to}}
    }
    moved,e:=make([]Revision,1,context.temp_allocator)
    if e!=nil {return .Out_Of_Memory}
    moved[0]=to
    tx.mapping[from]=moved
    return .None
}

// Rewrites every visible change that descends from a rewritten one onto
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
        c:=change_get(r.s,revision,context.temp_allocator) or_return
        from_tree:=parents_tree(r,old_parents[:]) or_return
        onto_tree:=parents_tree(r,new_parents[:]) or_return
        tree:=tree_rebase(&r.merger,c.tree,from_tree,onto_tree) or_return
        c.parents=new_parents[:]
        c.tree=tree
        c.written=time.now()._nsec
        change_sign_as(&c,&r.identity) or_return
        rewritten:=change_put(r.s,&c,&r.identity) or_return
        graph_extend(g,r.s,{rewritten}) or_return
        tx_rewrite(tx,revision,rewritten) or_return
    }
    return .None
}

// Keeps as heads only the visible changes no other head descends from.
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

// A new empty change on parents, made this workspace's working copy. closing,
// when given, describes the working change it leaves, in the same operation:
// a parent that names that change is the change as described. closed, when
// given with closing, is the revision of the working change the operation
// leaves in its place instead of writing one (change_close wrote it ahead, or
// it is the working change itself): Stale when it is no revision of it. A
// working change it leaves empty and undescribed, that nothing else stands on
// or names, goes from the view: its parent is visible in its place.
change_new :: proc(r:^Repo,parents:[]Revision,description:="",closing:Maybe(string)=nil,closed:=Revision{}) -> (revision:Revision,error:Error) {
    if len(parents)==0 || len(parents)>PARENTS_MAX {return {},.Invalid_Argument}
    tx:=tx_begin(r) or_return
    on:[PARENTS_MAX]Revision
    copy(on[:],parents)
    parents:=on[:len(parents)]
    left:=repo_working(r)
    if text,given:=closing.?;given {
        if left=={} {return {},.Stale}
        closed:=closed
        if closed=={} {
            closed=change_rewrite(&tx,left,text,{}) or_return
        } else if closed!=left {
            was:=change_get(r.s,left,context.temp_allocator) or_return
            now:=change_get(r.s,closed,context.temp_allocator) or_return
            if now.id!=was.id || !slice.equal(now.parents,was.parents) {return {},.Stale}
            tx_rewrite(&tx,left,closed) or_return
        }
        for &p in parents {
            if p==left {p=closed}
        }
        left=closed
    }
    tree:=parents_tree(r,parents) or_return
    revision=change_create(&tx,parents,tree,description) or_return
    workspace_point(&tx,r.workspace,revision) or_return
    if _,e:=append(&tx.view.heads,revision);e!=nil {return {},.Out_Of_Memory}
    if left!={} && !slice.contains(parents,left) {working_abandon(&tx,left) or_return}
    what:="new change"
    if text,given:=closing.?;given && text!="" {
        line:=text
        if cut:=strings.index_byte(line,'\n');cut>=0 {line=line[:cut]}
        what=strings.concatenate({"commit: ",line},context.temp_allocator)
    }
    tx_commit(&tx,.New,what) or_return
    return
}

// Takes the change left out of the view's heads when it is empty: no file of
// its own, no description, at most one parent, no bookmark and no workspace
// on it, and no visible change on top of it.
@(private)
working_abandon :: proc(tx:^Tx,left:Revision) -> Error {
    at,head:=slice.linear_search(tx.view.heads[:],left)
    if !head {return .None}
    for w in tx.view.workspaces {
        if w.revision==left {return .None}
    }
    for &b in tx.view.bookmarks {
        if slice.contains(b.terms.adds[:],left) {return .None}
    }
    c:=change_get(tx.r.s,left,context.temp_allocator) or_return
    if c.description!="" || len(c.parents)>1 {return .None}
    if base:=parents_tree(tx.r,c.parents) or_return;base!=c.tree {return .None}
    if len(c.parents)==1 {
        tx.view.heads[at]=c.parents[0]
    } else {
        ordered_remove(&tx.view.heads,at)
    }
    return .None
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
change_rewrite :: proc(tx:^Tx,revision:Revision,description:Maybe(string),tree:store.Hash) -> (rewritten:Revision,error:Error) {
    rewritten=change_written(tx.r,revision,description,tree) or_return
    tx_rewrite(tx,revision,rewritten) or_return
    return
}

// revision with another description or tree (zero keeps it), written to the
// store and named by no view.
@(private)
change_written :: proc(r:^Repo,revision:Revision,description:Maybe(string),tree:store.Hash) -> (written:Revision,error:Error) {
    c:=change_get(r.s,revision,context.temp_allocator) or_return
    if d,given:=description.?;given {c.description=d}
    if tree!={} {c.tree=tree}
    c.written=time.now()._nsec
    change_sign_as(&c,&r.identity) or_return
    return change_put(r.s,&c,&r.identity)
}

// The working change as closing describes it, written to the store and kept
// there, while the view and the operation log stay as they are: what a
// publish sends before change_new, given it as closed, makes it the operation.
change_close :: proc(r:^Repo,closing:string) -> (closed:Revision,error:Error) {
    working:=repo_working(r)
    if working=={} {return {},.Stale}
    closed=change_written(r,working,closing,{}) or_return
    return closed,store_error(store.commit(r.s))
}

change_describe :: proc(r:^Repo,revision:Revision,description:string) -> (rewritten:Revision,error:Error) {
    tx:=tx_begin(r) or_return
    rewritten=change_rewrite(&tx,revision,description,{}) or_return
    tx_commit(&tx,.Describe,"describe change") or_return
    return
}

// Gives revision the tree of another change; with paths, only the files at
// and under them, which it holds after as the other change does. A path that
// is none of the project, or that names no file of either change, is an
// Invalid_Argument that says why in refused, in the temp allocator.
change_restore :: proc(r:^Repo,revision:Revision,from:Revision,paths:[]string=nil,refused:^string=nil) -> (rewritten:Revision,error:Error) {
    source:=change_get(r.s,from,context.temp_allocator) or_return
    tree:=source.tree
    if len(paths)>0 {
        c:=change_get(r.s,revision,context.temp_allocator) or_return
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
            if !named {return {},refuse(refused,p,": neither change holds a file at or under it: name a path its diff lists")}
        }
        #reverse for f,k in files {
            if picked(f.path,paths) {unordered_remove(&files,k)}
        }
        for f in taken {
            if !picked(f.path,paths) {continue}
            if _,e:=append(&files,f);e!=nil {return {},.Out_Of_Memory}
        }
        slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
        tree=tree_build(r.s,files[:]) or_return
    }
    tx:=tx_begin(r) or_return
    rewritten=change_rewrite(&tx,revision,nil,tree) or_return
    tx_commit(&tx,.Restore,"restore change") or_return
    return
}

// Whether path is p or a file under the folder p.
path_under :: proc(path,p:string) -> bool {
    return path==p || (len(path)>len(p) && path[len(p)]=='/' && strings.has_prefix(path,p))
}

// What refuses a path that path_valid does.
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
split_tree :: proc(r:^Repo,c:^Change,paths:[]string,refused:^string) -> (tree:store.Hash,error:Error) {
    base:=parents_tree(r,c.parents) or_return
    diffs:=make([dynamic]Diff,context.temp_allocator)
    tree_diff(r.s,base,c.tree,&diffs,context.temp_allocator) or_return
    picked:=make([]bool,len(diffs),context.temp_allocator)
    for p in paths {
        hit:=false
        for d,k in diffs {
            if path_under(d.path,p) {picked[k],hit=true,true}
        }
        if !hit {return {},refuse(refused,p,": the change did not add, change or remove it: pick what its diff lists")}
    }
    if !slice.contains(picked,false) {return {},refuse(refused,"every file the change touched is picked: leave at least one to the second change")}

    files:=make([dynamic]File,context.temp_allocator)
    tree_files(r.s,base,&files,context.temp_allocator) or_return
    slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
    for d,k in diffs {
        if !picked[k] {continue}
        at,found:=slice.binary_search_by(files[:],d.path,proc(f:File,path:string) -> slice.Ordering {return slice.cmp(f.path,path)})
        switch {
        case d.after.address=={}: if found {ordered_remove(&files,at)}
        case found: files[at]={path=d.path,kind=d.after.kind,address=d.after.address,size=d.after.size}
        case:
            if _,e:=inject_at(&files,at,File{path=d.path,kind=d.after.kind,address=d.after.address,size=d.after.size});e!=nil {return {},.Out_Of_Memory}
        }
    }
    clash:[2]string
    tree,error=tree_build(r.s,files[:],clash=&clash)
    if error==.Invalid_Argument && clash[0]!="" {
        return {},refuse(refused,clash[0]," and ",clash[1],": the first change would hold a file and a folder of one name, or two names that differ only in case: pick both or neither")
    }
    return
}

// Splits revision in two by paths, each a file it added, changed or removed,
// or a folder whose files under it go too. The first keeps its id, created
// time, parents and description (description, when given, replaces it) and
// takes from it only the picked files over its parents' tree; the second, a
// new change on the first with no description, keeps its whole tree, and what
// pointed at revision (children, heads, bookmarks, workspaces) moves onto it.
// Both keep its coauthors and attachments, with its author among the
// coauthors when another key signs them. A working copy split this way keeps its files.
// The second takes the change's private files and the first its parents',
// since no private path is picked. An Invalid_Argument says why in refused,
// in the temp allocator.
change_split :: proc(r:^Repo,revision:Revision,paths:[]string,description:Maybe(string)=nil,refused:^string=nil) -> (first,second:Revision,error:Error) {
    if len(paths)==0 {return {},{},refuse(refused,"no path picked: name the files or folders the first change takes")}
    for p in paths {
        if !path_valid(p) {return {},{},refuse(refused,p,PATH_REFUSED)}
    }
    c:=change_get(r.s,revision,context.temp_allocator) or_return
    tree:=split_tree(r,&c,paths,refused) or_return

    now:=time.now()._nsec
    tx:=tx_begin(r) or_return
    head:=c
    change_sign_as(&head,&r.identity) or_return
    head.tree,head.written=tree,now
    if d,given:=description.?;given {head.description=d}
    first=change_put(r.s,&head,&r.identity) or_return
    parents:=[1]Revision{first}
    rest:=Change{id=random_id(Change_Id),tree=c.tree,author=r.identity.key,created=now,written=now,parents=parents[:],coauthors=head.coauthors,attachments=c.attachments}
    second=change_put(r.s,&rest,&r.identity) or_return
    if _,e:=append(&tx.rewrites,Rewrite{revision,first});e!=nil {return {},{},.Out_Of_Memory}
    tx_rewrite(&tx,revision,second) or_return
    tx_commit(&tx,.Rewrite,"split change") or_return
    return
}

// Records tree as this workspace's working copy: what a snapshot writes. The
// same revision when the tree did not change.
change_snapshot :: proc(r:^Repo,tree:store.Hash) -> (revision:Revision,error:Error) {
    working:=repo_working(r)
    if working=={} {return {},.Stale}
    c:=change_get(r.s,working,context.temp_allocator) or_return
    if c.tree==tree {return working,.None}
    tx:=tx_begin(r) or_return
    revision=change_rewrite(&tx,working,nil,tree) or_return
    tx_commit(&tx,.Snapshot,"snapshot working copy") or_return
    return
}

// Drops bookmarks that came down to nothing.
@(private)
bookmarks_prune :: proc(v:^View) {
    for k:=0;k<len(v.bookmarks); {
        b:=&v.bookmarks[k]
        if value,resolved:=terms_resolved(&b.terms);resolved && value=={} {
            delete(b.name,v.bookmarks.allocator)
            terms_destroy(&b.terms)
            ordered_remove(&v.bookmarks,k)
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

// Points the bookmark name at revision; zero removes it.
bookmark_set :: proc(r:^Repo,name:string,revision:Revision) -> Error {
    if !bookmark_name_valid(name) {return .Invalid_Argument}
    tx:=tx_begin(r) or_return
    b:=view_bookmark(&tx.view,name)
    switch {
    case b==nil && revision=={}: return .None
    case b==nil:
        single:=[1]Revision{revision}
        bookmark_add(&tx.view,name,single[:],nil) or_return
    case revision=={}:
        for &x,k in tx.view.bookmarks {
            if x.name!=name {continue}
            terms_destroy(&x.terms)
            ordered_remove(&tx.view.bookmarks,k)
            break
        }
    case:
        clear(&b.terms.adds)
        clear(&b.terms.removes)
        if _,e:=append(&b.terms.adds,revision);e!=nil {return .Out_Of_Memory}
    }
    return tx_commit(&tx,.Bookmark,"set bookmark")
}

// Adds a workspace whose working copy is a new empty change on parent.
workspace_add_to_view :: proc(r:^Repo,id:Workspace_Id,parent:Revision) -> (revision:Revision,error:Error) {
    if view_workspace(&r.view,id)!={} {return {},.Invalid_Argument}
    tx:=tx_begin(r) or_return
    parents:=[1]Revision{parent}
    tree:=parents_tree(r,parents[:]) or_return
    revision=change_create(&tx,parents[:],tree,"") or_return
    workspace_point(&tx,id,revision) or_return
    tx_commit(&tx,.Workspace,"add workspace") or_return
    return
}

// Takes back what op did, keeping what came after it: the view of the
// undone operation's parent merged with the current one against op's.
// Pruned when op is a prune or came before one the repository stands after;
// Merged when op only merged operations workspaces wrote apart: the engine
// made it and it holds no edit of its own, so what to take back is one of the
// operations under it (op_undo_target). Taking back an undo is a redo, and
// the operation it writes is described as one.
op_undo :: proc(r:^Repo,op:store.Hash) -> Error {
    undone:=op_get(r.s,op,context.temp_allocator) or_return
    if len(undone.parents)==0 {return .Invalid_Argument}
    if undone.kind==.Prune || (op_pruned(r.s,r.op,op) or_return) {return .Pruned}
    if undone.kind==.Merge {return .Merged}
    tx:=tx_begin(r) or_return
    view_take_back(r,&tx.view,&undone) or_return
    word,what:="undo: ",undone.description
    if undone.kind==.Undo {
        word="redo: "
        if again,e:=op_get(r.s,undone.undone,context.temp_allocator);e==.None {what=again.description}
    }
    return tx_commit(&tx,.Undo,strings.concatenate({word,what},context.temp_allocator),undone=op)
}

// Takes what undone did out of view: the view of its first parent merged with
// view against undone's.
@(private)
view_take_back :: proc(r:^Repo,view:^View,undone:^Operation) -> Error {
    parent:=op_get(r.s,undone.parents[0],context.temp_allocator) or_return
    base,theirs:View
    view_init(&base,context.temp_allocator)
    view_init(&theirs,context.temp_allocator)
    view_get(r.s,undone.view,&base) or_return
    view_get(r.s,parent.view,&theirs) or_return
    ours:=view_clone(view,context.temp_allocator) or_return
    return view_merge(&base,&ours,&theirs,view)
}

// The operation of r's workspace at or under op: op, or, past the merges of
// operation heads from it down, the one under each merge that this workspace
// wrote, else the newest of its parents.
@(private)
op_own :: proc(r:^Repo,op:store.Hash) -> (own:store.Hash,error:Error) {
    own=op
    for _ in 0..<OP_MERGES_PASSED {
        o:=op_get(r.s,own,context.temp_allocator) or_return
        if o.kind!=.Merge || len(o.parents)==0 {return own,.None}
        newest:=i64(min(i64))
        for p in o.parents {
            parent:=op_get(r.s,p,context.temp_allocator) or_return
            if parent.workspace==r.workspace {
                own=p
                break
            }
            if parent.time>newest {own,newest=p,parent.time}
        }
    }
    return {},.Merged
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

// The operation an undo in r's workspace takes back: the newest one that is
// not an undo, read past the merges of operation heads and past each undo and
// redo above it to where that one left the repository. So a row of undos walks
// back one operation each instead of taking the last undo back. An undo takes
// back neither the repository's first operation (Invalid_Argument) nor a
// prune (Pruned).
op_undo_target :: proc(r:^Repo) -> (op:store.Hash,error:Error) {
    op,_,error=op_undo_from(r,r.op)
    return
}

// op_undo_target for a repository that stood on from, and what that
// operation's first parent is: where its undo leaves the repository.
@(private)
op_undo_from :: proc(r:^Repo,from:store.Hash) -> (op,under:store.Hash,error:Error) {
    op=from
    for {
        op=op_own(r,op) or_return
        o,kept:=op_get_kept(r.s,op)
        switch {
        case !kept || o.kind==.Prune: return {},{},.Pruned
        case o.kind!=.Undo && len(o.parents)==0: return {},{},.Invalid_Argument
        case o.kind!=.Undo: return op,o.parents[0],.None
        }
        op,_=op_under(r,&o) or_return
    }
}

// Takes back every operation since to in one undo, each as an undo of its
// own would (op_undo_target): the repository is where to left it, and one
// redo does them all again. steps: how many it took back. Invalid_Argument
// when the walk does not pass to or the repository stands there already,
// Pruned when a prune stands before it.
op_undo_to :: proc(r:^Repo,to:store.Hash) -> (steps:int,error:Error) {
    tx:=tx_begin(r) or_return
    oldest:store.Hash
    taken:Operation
    for at:=r.op;at!=to; {
        target,under:=op_undo_from(r,at) or_return
        if target==to {break}
        taken=op_get(r.s,target,context.temp_allocator) or_return
        view_take_back(r,&tx.view,&taken) or_return
        oldest,at=target,under
        steps+=1
    }
    if steps==0 {return 0,.Invalid_Argument}
    return steps,tx_commit(&tx,.Undo,strings.concatenate({"undo: ",taken.description},context.temp_allocator),undone=oldest)
}

// The undo a redo in r's workspace takes back: the newest operation when it
// is an undo, or, past the redos above it, the undo each of them left
// standing. Missing when the repository stands on no undo: there is nothing
// to redo.
op_redo_target :: proc(r:^Repo) -> (op:store.Hash,error:Error) {
    op=r.op
    for {
        op=op_own(r,op) or_return
        o:=op_get(r.s,op,context.temp_allocator) or_return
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
                target,below,te:=op_undo_from(r,from)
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
    repo_refresh(r) or_return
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
