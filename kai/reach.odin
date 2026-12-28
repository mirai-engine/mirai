package kai

import "core:mem"
import "core:slice"
import "core:strings"
import "kai:store"

// What a ref of a Kai namespace reaches, said once. The store's sweep follows
// refs and the chunks of objects, never an address a Kai record holds, so
// every link inside a record is named here, by the kind of object it names:
// the sweep keeps all of it (store_live) and a pull fetches what is missing of
// it (closure_walk). A new kind of object that names another object adds its
// case to walk_children, and nothing else.

// What an object of a walk is, and so what it names.
@(private)
Walk_Kind :: enum u8 {
    Commit,Folder,Conflict,File, // a project's history: a file is bytes with no Kai kind
    Told,                        // what a server said of a team or of a repository
}

@(private)
Walk_Item :: struct {address:store.Hash,kind:Walk_Kind}

@(private)
Walk :: struct {
    s:^store.Store,
    whole:bool,   // an object is here only when every chunk of it is, not its root alone
    scratch:[]u8, // of whole
    seen:map[Walk_Item]struct{}, // across the walks of one Walk
    skip:[]store.Hash, // sorted: files the next walk does not keep, unless an earlier one did
    tree:[dynamic]Tree_Entry,
    terms:Terms(Term),
}

@(private)
walk_make :: proc(s:^store.Store,whole:bool) -> Walk {
    w:=Walk{s=s,whole=whole,seen=make(map[Walk_Item]struct{},allocator=context.temp_allocator),tree=make([dynamic]Tree_Entry,context.temp_allocator),terms=terms_make(Term,context.temp_allocator)}
    if whole {w.scratch=scratch_make()}
    return w
}

// The item a ref names, by the kind of its object, for the sweep: whatever
// namespace holds it. An operation is not one: op_retained walks them. An
// object that is here and does not say its kind is an error.
@(private)
ref_item :: proc(s:^store.Store,address:store.Hash) -> (item:Walk_Item,error:Error) {
    kind,e:=object_kind_read(s,address)
    if e!=.None && e!=.Missing {return {},e}
    #partial switch kind {
    case .Commit: return {address,.Commit},.None
    case .Told: return {address,.Told},.None
    }
    return {address,.File},.None
}

// Pushes the objects item names onto stack. An error says that what it names
// is not known: item, or the kind of what it attaches, does not read.
@(private)
walk_children :: proc(w:^Walk,item:Walk_Item,stack:^[dynamic]Walk_Item) -> Error {
    s:=w.s
    switch item.kind {
    case .Commit:
        c:=commit_get(s,item.address,context.temp_allocator) or_return
        for p in c.parents {append(stack,Walk_Item{p,.Commit})}
        append(stack,Walk_Item{c.tree,.Folder})
        unknown:Error
        for a in c.attachments {
            kind,e:=attachment_kind_read(s,a)
            if e!=.None && e!=.Missing {unknown=e}
            append(stack,Walk_Item{a.object,kind})
        }
        return unknown
    case .Folder:
        clear(&w.tree)
        folder_get(s,item.address,&w.tree,nil,context.temp_allocator) or_return
        for entry in w.tree {
            append(stack,Walk_Item{entry.address,walk_kind(entry.kind)})
        }
    case .Conflict:
        clear(&w.terms.adds)
        clear(&w.terms.removes)
        conflict_get(s,item.address,&w.terms) or_return
        for list in ([2][]Term{w.terms.adds[:],w.terms.removes[:]}) {
            for t in list {append(stack,Walk_Item{t.address,walk_kind(t.kind)})}
        }
    case .Told:
        revisions,_:=told_read(s,item.address,context.temp_allocator) or_return
        for r in revisions {append(stack,Walk_Item{r,.Commit})}
    case .File:
    }
    return .None
}

// What a walk takes an entry of a folder for.
@(private)
walk_kind :: proc "contextless" (kind:Entry_Kind) -> Walk_Kind {
    switch kind {
    case .File,.Executable: return .File
    case .Folder: return .Folder
    case .Conflict: return .Conflict
    }
    return .File
}

// What a walk takes what a commit attaches for. The code of a Nexus change is a
// tree of its own, and so is whatever else of a commit's is a record here: what
// it names stays, is checked and travels with it. The rest is bytes.
@(private)
attachment_kind :: proc(s:^store.Store,a:Attachment) -> Walk_Kind {
    kind,_:=attachment_kind_read(s,a)
    return kind
}

@(private)
attachment_kind_read :: proc(s:^store.Store,a:Attachment) -> (kind:Walk_Kind,error:Error) {
    if a.type==ATTACHED_NEXUS_CODE {return .Folder,.None}
    record,e:=object_kind_read(s,a.object)
    #partial switch record {
    case .Folder: return .Folder,e
    case .Conflict: return .Conflict,e
    }
    return .File,e
}

// The objects roots reach: present gets those in the store (whole, when the
// walk asks it), missing those that are not (what lies under them is not
// walked). An object is walked once per kind it is named as, so one both a
// file and a record is listed twice and read as the record. A walk that is not
// whole is a sweep's: it ends at a record that is here and does not read, since
// what it names is not known, and a file whose root does not read is present.
@(private)
walk_all :: proc(w:^Walk,roots:[]Walk_Item,present,missing:^[dynamic]Walk_Item) -> Error {
    stack:=make([dynamic]Walk_Item,context.temp_allocator)
    append(&stack,..roots)
    empty:=empty_address()
    for len(stack)>0 {
        item:=pop(&stack)
        if item.address=={} || item in w.seen || item.kind==.File && hash_listed(w.skip,item.address) {continue}
        w.seen[item]={}
        e:=Error.None
        if w.whole {
            if !object_whole(w.s,item.address,w.scratch) {e=.Missing}
        } else {
            e=object_reads(w.s,item.address)
            if e==.Corrupt && item.kind==.File {e=.None}
        }
        if e==.Missing {
            if item.address!=empty {append(missing,item)}
            continue
        }
        if e!=.None {return e}
        append(present,item)
        e=walk_children(w,item,&stack)
        if !w.whole && e!=.None && e!=.Missing {return e}
    }
    return .None
}

// The Kai objects reachable from revisions: commits, their parents, their
// trees, folders, conflicts and files, and the objects they attach. present
// gets those whole in the store, missing those that are not (what lies under
// them is not walked): an object whose root arrived and part of whose chunks
// are still coming is missing, so a pull cut midway never reads as complete.
closure_walk :: proc(s:^store.Store,revisions:[]Revision,present,missing:^[dynamic]store.Hash) {
    roots:=make([dynamic]Walk_Item,0,len(revisions),context.temp_allocator)
    for r in revisions {append(&roots,Walk_Item{r,.Commit})}
    w:=walk_make(s,true)
    here:=make([dynamic]Walk_Item,context.temp_allocator)
    lacking:=make([dynamic]Walk_Item,context.temp_allocator)
    _=walk_all(&w,roots[:],&here,&lacking)
    if present!=nil {for x in here {append(present,x.address)}}
    for x in lacking {append(missing,x.address)}
}

@(private)
object_present :: proc(s:^store.Store,address:store.Hash) -> bool {return object_reads(s,address)==.None}

// Whether the root of the object at address reads: Missing when it is not here.
@(private)
object_reads :: proc(s:^store.Store,address:store.Hash) -> Error {
    o,e:=store.object_open(s,address)
    if e==.None {store.object_close(&o)}
    return store_error(e)
}

// Whether every chunk of the object at address is in the store. Its nodes are
// read into scratch (store.CHUNK_MAX bytes, scratch_make), which a walk
// allocates once.
object_whole :: proc(s:^store.Store,address:store.Hash,scratch:[]u8) -> bool {
    return len(scratch)>=store.CHUNK_MAX && node_whole(s,address,scratch,0)
}

scratch_make :: proc() -> []u8 {
    buffer,_:=make([]u8,store.CHUNK_MAX,context.temp_allocator)
    return buffer
}

@(private)
node_whole :: proc(s:^store.Store,address:store.Hash,buffer:[]u8,depth:int) -> bool {
    if depth>store.NODE_LEVEL_MAX {return false}
    bytes,e:=store.chunk_read(s,address,buffer)
    if e!=.None {return false}
    n,parse_error:=store.node_parse(bytes)
    if parse_error!=.None {return false}
    entries,clone_error:=slice.clone(n.entries,context.temp_allocator)
    if clone_error!=nil {return false}
    level:=n.level
    for entry in entries {
        if level>0 {
            if !node_whole(s,entry.address,buffer,depth+1) {return false}
        } else if !store.chunk_here(s,entry.address) {
            return false
        }
    }
    return true
}

// What a push, a pull and a server's check of a head walk of a project's
// history: the objects some revisions reach that others do not, each once,
// by what they are. A commit and a folder are read to find what they name, so
// one that is not here ends in missing and nothing under it is walked; a file
// names nothing and is listed whether it is here or not.
Span :: struct {
    seen:map[Walk_Item]struct{}, // by address and kind: bytes walked as a file are still read where an entry names them as a record
    commits:[dynamic]Revision,   // a commit before its parents
    folders:[dynamic]store.Hash, // folders and conflicts, each before what it names
    files:[dynamic]store.Hash,   // files and attachments
    missing:[dynamic]store.Hash, // commits, folders and conflicts that are not here
    obliterated:[]store.Hash,    // sorted: files removed from the repository for good, which files leaves out; its setter's
    stack:[dynamic]Walk_Item,
    tree:[dynamic]Tree_Entry,
    terms:Terms(Term),
}

span_make :: proc(allocator:=context.temp_allocator) -> Span {
    return {
        seen=make(map[Walk_Item]struct{},allocator=allocator),
        commits=make([dynamic]Revision,allocator),folders=make([dynamic]store.Hash,allocator),
        files=make([dynamic]store.Hash,allocator),missing=make([dynamic]store.Hash,allocator),
        stack=make([dynamic]Walk_Item,allocator),tree=make([dynamic]Tree_Entry,allocator),terms=terms_make(Term,allocator),
    }
}

// Leaves out of the walks that follow every commit revisions reach, and the
// trees and attachments of revisions themselves: what the other end of a push or a pull is
// known to hold.
span_skip :: proc(s:^store.Store,r:^Span,revisions:[]Revision) {
    for revision in revisions {
        c:=commit_get(s,revision,context.temp_allocator) or_continue
        span_tree(s,r,c.tree,false)
        for a in c.attachments {span_item(s,r,{a.object,attachment_kind(s,a)},false)}
    }
    commits:=make([dynamic]Revision,context.temp_allocator)
    append(&commits,..revisions)
    for len(commits)>0 {
        revision:=pop(&commits)
        if (Walk_Item{revision,.Commit}) in r.seen {continue}
        r.seen[{revision,.Commit}]={}
        if c,e:=commit_get(s,revision,context.temp_allocator);e==.None {append(&commits,..c.parents)}
    }
}

// Ends the walks that follow at the commits revisions, whose trees they still
// read where another commit names them.
span_stop :: proc(r:^Span,revisions:[]Revision) {
    for revision in revisions {r.seen[{revision,.Commit}]={}}
}

// Whether the walks so far reached the commit revision.
span_reached :: proc(r:^Span,revision:Revision) -> bool {return Walk_Item{revision,.Commit} in r.seen}

// Walks what revisions reach that the walks before did not.
span_history :: proc(s:^store.Store,r:^Span,revisions:[]Revision) {
    commits:=make([dynamic]Revision,context.temp_allocator)
    append(&commits,..revisions)
    for len(commits)>0 {
        revision:=pop(&commits)
        if revision=={} || (Walk_Item{revision,.Commit}) in r.seen {continue}
        r.seen[{revision,.Commit}]={}
        c,e:=commit_get(s,revision,context.temp_allocator)
        if e!=.None {
            append(&r.missing,revision)
            continue
        }
        append(&r.commits,revision)
        span_tree(s,r,c.tree,true)
        for a in c.attachments {span_item(s,r,{a.object,attachment_kind(s,a)},true)}
        append(&commits,..c.parents)
    }
}

// Walks the tree of one revision alone: what a checkout of it reads.
span_checkout :: proc(s:^store.Store,r:^Span,revision:Revision) -> Error {
    c:=commit_get(s,revision,context.temp_allocator) or_return
    span_tree(s,r,c.tree,true)
    return .None
}

@(private)
span_tree :: proc(s:^store.Store,r:^Span,root:store.Hash,collect:bool) {
    span_item(s,r,{root,.Folder},collect)
}

// What span_checkout collects of the entries of revision's tree at the paths
// only holds (only_holds), with the folders on their way.
span_paths :: proc(s:^store.Store,r:^Span,revision:Revision,only:[]string) -> Error {
    c:=commit_get(s,revision,context.temp_allocator) or_return
    paths_walk(s,r,c.tree,"",only,0)
    return .None
}

@(private)
paths_walk :: proc(s:^store.Store,r:^Span,address:store.Hash,prefix:string,only:[]string,depth:int) {
    entries:=make([dynamic]Tree_Entry,context.temp_allocator)
    if _,e:=folder_get(s,address,&entries,nil,context.temp_allocator);e!=.None || depth>DEPTH_MAX {
        append(&r.missing,address)
        return
    }
    append(&r.folders,address)
    for e in entries {
        path:=prefix==""?e.name:strings.concatenate({prefix,"/",e.name},context.temp_allocator)
        if only_holds(only,path) {
            span_item(s,r,{e.address,walk_kind(e.kind)},true)
            continue
        }
        if e.kind!=.Folder {continue}
        for p in only {
            if !path_under(p,path) {continue}
            paths_walk(s,r,e.address,path,only,depth+1)
            break
        }
    }
}

@(private)
span_item :: proc(s:^store.Store,r:^Span,root:Walk_Item,collect:bool) {
    empty:=empty_address()
    clear(&r.stack)
    append(&r.stack,root)
    for len(r.stack)>0 {
        item:=pop(&r.stack)
        if item.address=={} || item in r.seen {continue}
        r.seen[item]={}
        #partial switch item.kind {
        case .File:
            if collect && item.address!=empty && !hash_listed(r.obliterated,item.address) {append(&r.files,item.address)}
        case .Folder:
            clear(&r.tree)
            if _,e:=folder_get(s,item.address,&r.tree,nil,context.temp_allocator);e!=.None {
                if collect {append(&r.missing,item.address)}
                continue
            }
            if collect {append(&r.folders,item.address)}
            for entry in r.tree {append(&r.stack,Walk_Item{entry.address,walk_kind(entry.kind)})}
        case .Conflict:
            clear(&r.terms.adds)
            clear(&r.terms.removes)
            if conflict_get(s,item.address,&r.terms)!=.None {
                if collect {append(&r.missing,item.address)}
                continue
            }
            if collect {append(&r.folders,item.address)}
            for list in ([2][]Term{r.terms.adds[:],r.terms.removes[:]}) {
                for t in list {append(&r.stack,Walk_Item{t.address,walk_kind(t.kind)})}
            }
        }
    }
}

// Appends the chunks of the object at address that skip does not hold, each
// node after what it names, so whoever receives them in order never holds a
// node without what is under it. Missing when a node of it is not here.
// scratch: store.CHUNK_MAX bytes. nodes, when given, takes the nodes instead.
object_chunks :: proc(s:^store.Store,address:store.Hash,scratch:[]u8,skip:^map[store.Hash]struct{},out:^[dynamic]store.Hash,nodes:^[dynamic]store.Hash=nil) -> Error {
    return node_chunks(s,address,scratch,skip,out,nodes!=nil?nodes:out,0)
}

@(private)
node_chunks :: proc(s:^store.Store,address:store.Hash,scratch:[]u8,skip:^map[store.Hash]struct{},out,nodes:^[dynamic]store.Hash,depth:int) -> Error {
    if depth>store.NODE_LEVEL_MAX {return .Corrupt}
    if skip!=nil {
        if address in skip {return .None}
        skip[address]={}
    }
    bytes,e:=store.chunk_read(s,address,scratch)
    if e!=.None {return store_error(e)}
    n,parse_error:=store.node_parse(bytes)
    if parse_error!=.None {return .Corrupt}
    entries,clone_error:=slice.clone(n.entries,context.temp_allocator)
    if clone_error!=nil {return .Out_Of_Memory}
    defer delete(entries,context.temp_allocator)
    for entry in entries {
        if n.level>0 {
            node_chunks(s,entry.address,scratch,skip,out,nodes,depth+1) or_return
            continue
        }
        if skip!=nil {
            if entry.address in skip {continue}
            skip[entry.address]={}
        }
        append(out,entry.address)
    }
    append(nodes,address)
    return .None
}

// The pieces of the object at address in their order, each with its bytes, appended to out.
object_leaves :: proc(s:^store.Store,address:store.Hash,scratch:[]u8,out:^[dynamic]store.Entry,depth:=0) -> Error {
    if depth>store.NODE_LEVEL_MAX {return .Corrupt}
    bytes,e:=store.chunk_read(s,address,scratch)
    if e!=.None {return store_error(e)}
    n,parse_error:=store.node_parse(bytes)
    if parse_error!=.None {return .Corrupt}
    entries,me:=slice.clone(n.entries,context.temp_allocator)
    if me!=nil {return .Out_Of_Memory}
    level:=n.level
    for x in entries {
        if level==0 {append(out,x)} else {object_leaves(s,x.address,scratch,out,depth+1) or_return}
    }
    return .None
}

// Appends the chunks of the tree at root and of its files that skip does not hold,
// each node after what it names. r keeps what was walked, so of several trees each
// folder is read once. Missing when a folder, or a node of a file, is not in s; a
// chunk of a file is named whether it is or not. names, when given, takes instead
// what says the names, the sizes and the pieces of the files.
tree_chunks :: proc(s:^store.Store,r:^Span,root:store.Hash,skip:^map[store.Hash]struct{},out:^[dynamic]store.Hash,names:^[dynamic]store.Hash=nil) -> Error {
    missing,folders,files:=len(r.missing),len(r.folders),len(r.files)
    span_tree(s,r,root,true)
    if len(r.missing)>missing {return .Missing}
    scratch:=scratch_make()
    for a in r.files[files:] {object_chunks(s,a,scratch,skip,out,names) or_return}
    #reverse for a in r.folders[folders:] {object_chunks(s,a,scratch,skip,names!=nil?names:out) or_return}
    return .None
}

// The children of the node whose bytes these are that s lacks, for a fetch
// that goes down an object level by level: nodes to read next, then leaves.
node_lacking :: proc(s:^store.Store,bytes:[]u8,nodes,leaves:^[dynamic]store.Hash) -> Error {
    n,e:=store.node_parse(bytes)
    if e!=.None {return .Corrupt}
    for entry in n.entries {
        if store.chunk_here(s,entry.address) {
            // A node here may lack what is under it: it is read again.
            if n.level>0 {append(nodes,entry.address)}
            continue
        }
        append(n.level>0?nodes:leaves,entry.address)
    }
    return .None
}

// How many objects target reaches, beyond what known reach, are not whole in
// s: what a server asks before a ref moves to target, so no ref ever names a
// history with a hole. A file of obliterated (sorted) is a hole the
// repository declares, never one that lacks. Unauthorized when a commit among
// them is not signed by its author.
history_lacking :: proc(s:^store.Store,known:[]Revision,target:Revision,obliterated:[]store.Hash=nil) -> (lacking:int,error:Error) {
    r:=span_make()
    r.obliterated=obliterated
    span_skip(s,&r,known)
    span_history(s,&r,{target})
    lacking=len(r.missing)
    for revision in r.commits {
        bytes,e:=object_get(s,revision,.Commit,context.temp_allocator)
        if e!=.None {
            lacking+=1
            continue
        }
        verified:=commit_verify(bytes)
        delete(bytes,context.temp_allocator)
        if !verified {return 0,.Unauthorized}
    }
    scratch:=scratch_make()
    for address in r.files {
        if !object_whole(s,address,scratch) {lacking+=1}
    }
    return lacking,.None
}

// The first object of gone (sorted) the tree of revision names; zero when
// none: a ref that would name it again is refused.
tree_names :: proc(s:^store.Store,revision:Revision,gone:[]store.Hash) -> (object:store.Hash,error:Error) {
    if len(gone)==0 {return}
    r:=span_make()
    span_checkout(s,&r,revision) or_return
    for a in r.files {
        if hash_listed(gone,a) {return a,.None}
    }
    return
}

// Whether address is in list, sorted.
hash_listed :: proc(list:[]store.Hash,address:store.Hash) -> bool {
    _,found:=slice.binary_search_by(list,address,proc(a,b:store.Hash) -> slice.Ordering {
        a,b:=a,b
        return slice.Ordering(mem.compare(a[:],b[:]))
    })
    return found
}

// Writes a prune (repo_prune) at now (ns) into the operation log of every
// repository of s: a sweep that names what store_live names then reclaims
// what only the operations past the retention reached. Where store_live does
// not say what stays, no log is touched and its error is this one's.
store_prune :: proc(s:^store.Store,now:i64) -> Error {
    live:=make([dynamic]store.Hash,context.temp_allocator)
    store_live(s,&live) or_return
    namespaces,e:=store.ref_namespaces(s,context.temp_allocator)
    if e!=.None {return store_error(e)}
    for namespace in namespaces {
        if !strings.has_prefix(namespace,LOCAL_PREFIX) || len(namespace)!=len(LOCAL_PREFIX)+2*size_of(Repo_Id) {continue}
        id:Repo_Id
        if !hex_parse(namespace[len(LOCAL_PREFIX):],id[:]) {continue}
        r:Repo
        if oe:=repo_open(&r,s,id,{},{},allocator=context.temp_allocator);oe!=.None {
            if oe==.Missing {continue}
            return oe
        }
        pe:=repo_prune(&r,now)
        repo_close(&r)
        if pe!=.None {return pe}
    }
    return store_error(store.commit(s))
}

// Files removed for good from a repository of a server (its refs' tombstones),
// as a machine's sweep leaves them: what the workspaces of the repository and
// what its server said of it reach of them goes, unless a root of another
// repository of the store reaches the same bytes.
Tombstones :: struct {
    locals:[]Repo_Id,     // the local repositories that are workspaces of it
    told:string,          // the name what its server said of it is kept under (told_set)
    objects:[]store.Hash, // sorted
}

// What a sweep of s keeps that no ref names directly, since the sweep follows
// refs and the chunks of objects, not the links inside Kai records: the
// operations each repository's log reaches (op_retained) and their views, and
// everything the refs of every other namespace reach (reach.odin): the
// versions of each team, the closures of the commits the views and the shared
// branches name, and every object of the outputs of the derived data kept;
// but the files of gone that only the roots of their repository reach. An
// error, and then nothing may be swept, when a record that is here does not
// read, as one another version of Kai wrote: what it names is not known, and a
// sweep would take it.
store_live :: proc(s:^store.Store,live:^[dynamic]store.Hash,gone:[]Tombstones=nil) -> Error {
    namespaces,e:=store.ref_namespaces(s,context.temp_allocator)
    if e!=.None {return store_error(e)}
    // The roots of no repository of gone, then those of each of them.
    groups:=make([][dynamic]Walk_Item,len(gone)+1,context.temp_allocator)
    for &g in groups {g=make([dynamic]Walk_Item,context.temp_allocator)}
    for namespace in namespaces {
        refs,le:=store.ref_list(s,namespace,context.temp_allocator)
        if le!=.None {return store_error(le)}
        if !strings.has_prefix(namespace,LOCAL_PREFIX) || len(namespace)!=len(LOCAL_PREFIX)+2*size_of(Repo_Id) {
            for ref in refs {
                at:=0
                for x,i in gone {
                    if namespace==SERVER_NAMESPACE && ref.name==x.told {at=i+1}
                }
                item,ie:=ref_item(s,ref.hash)
                // A damaged result of a cache is built again, and holds nothing else.
                if ie==.Corrupt && strings.has_prefix(namespace,store.CACHE_PREFIX) && object_reads(s,ref.hash)==.Corrupt {item,ie={ref.hash,.File},.None}
                if ie!=.None {return ie}
                append(&groups[at],item)
            }
            continue
        }
        id:Repo_Id
        hex_parse(namespace[len(LOCAL_PREFIX):],id[:])
        roots:=&groups[0]
        for x,i in gone {
            if slice.contains(x.locals,id) {roots=&groups[i+1]}
        }
        heads:=make([dynamic]store.Hash,context.temp_allocator)
        for ref in refs {
            if strings.has_prefix(ref.name,"ws-") {append(&heads,ref.hash)}
        }
        ops:=make([dynamic]store.Hash,context.temp_allocator)
        op_retained(s,heads[:],&ops) or_return
        for address in ops {
            append(live,address)
            o:=op_get(s,address,context.temp_allocator) or_return
            append(live,o.view)
            v:View
            view_init(&v,context.temp_allocator)
            if e:=view_get(s,o.view,&v);e==.Missing {continue} else if e!=.None {return e}
            for h in v.heads {append(roots,Walk_Item{h,.Commit})}
            for x in v.workspaces {append(roots,Walk_Item{x.revision,.Commit})}
            for b in v.branches {
                for r in b.terms.adds {append(roots,Walk_Item{r,.Commit})}
                for r in b.terms.removes {append(roots,Walk_Item{r,.Commit})}
            }
        }
    }
    w:=walk_make(s,false)
    present:=make([dynamic]Walk_Item,context.temp_allocator)
    missing:=make([dynamic]Walk_Item,context.temp_allocator)
    for g,i in groups {
        w.skip=i>0?gone[i-1].objects:nil
        walk_all(&w,g[:],&present,&missing) or_return
    }
    for x in present {append(live,x.address)}
    return .None
}
