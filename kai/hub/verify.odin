package hub

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What `mirai kai serve --verify` checks of a server's folder, with no server
// running on it: after a death, before a start, or between two steps of a
// test. Every document of an org and of the repositories it lists decodes;
// every bookmark and device head of a repository reaches only objects its
// store holds whole, each chunk read and checked against its address (a local
// read checks none); every key of an org's cache names an output it holds
// whole; and the scrub of each store, of what every pack committed, sealed or
// not, finds nothing damaged and no pack that does not read. It writes no
// chunk: a damaged one is said and left as it is.

@(private)
Verify :: struct {
    sv:Server, // its root and its backing alone: nothing listens and no secret is read
    out:io.Writer,
    problems:int,
}

// What is wrong with an object, or with a chunk of it.
@(private)
Fault :: enum u8 {None,Missing,Unreadable}

@(private)
FAULTS :: [Fault]string{.None="",.Missing="is missing",.Unreadable="does not read"}

// The chunks of one store looked at so far: a node stands for all under it.
@(private)
Checked :: struct {
    s:^store.Store,
    chunks:map[Checked_Key]Fault,
    buffer:[]u8, // store.CHUNK_MAX bytes
}

// A chunk read as a node and as a leaf are two checks: a leaf's bytes may be
// those of a node whose children nobody holds.
@(private)
Checked_Key :: struct {address:store.Hash,node:bool}

// Writes one line to out for each problem of the server's folder at root and
// counts them. A ref is charged with what the refs before it did not reach,
// and its line names the first object of it that is missing or does not read.
server_verify :: proc(root:string,out:io.Writer) -> (problems:int) {
    v:=Verify{out=out}
    sv:=&v.sv
    sv.allocator,sv.root=context.allocator,root
    // What a walk of one store takes is freed before the next, and what the
    // caller keeps in its temp allocator, as the text out writes, stays.
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,sv.allocator,sv.allocator)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    state:=strings.concatenate({root,"/state"},context.temp_allocator)
    if !os.is_dir(state) || !folder_init(&sv.folder,state,sv.allocator) {
        problem(&v,"%s holds no state of a Kai server",root)
        return v.problems
    }
    defer folder_destroy(&sv.folder)
    sv.backing=folder_backing(&sv.folder)
    orgs,e:=authority.orgs_list(sv.backing)
    if e!=.None {problem(&v,"the orgs of the server do not list: %s",authority.error_text(e))}
    Place :: struct {org:kai.Org_Id,repo:kai.Repo_Id}
    places:=make([dynamic]Place,sv.allocator)
    defer delete(places)
    for org in orgs {
        o,oe:=authority.org_read(sv.backing,org)
        if oe!=.None {
            problem(&v,"org %s: its document does not read: %s",id_text(org),authority.error_text(oe))
            continue
        }
        for r in o.repos {append(&places,Place{org,r.id})}
        append(&places,Place{org,kai.CACHE})
    }
    for p in places {
        free_all(context.temp_allocator)
        verify_store(&v,p.org,p.repo)
    }
    return v.problems
}

@(private)
problem :: proc(v:^Verify,format:string,args:..any) {
    v.problems+=1
    fmt.wprintfln(v.out,format,..args)
}

// Checks the store of a repository of org against its refs, or that of its
// cache (kai.CACHE) against its keys.
@(private)
verify_store :: proc(v:^Verify,org:kai.Org_Id,repo:kai.Repo_Id) {
    sv:=&v.sv
    what:=repo==kai.CACHE?fmt.tprintf("org %s cache",id_text(org)):fmt.tprintf("org %s repository %s",id_text(org),id_text(repo))
    refs:authority.Refs
    if repo!=kai.CACHE {
        e:authority.Error
        if refs,e=authority.refs_read(sv.backing,org,repo,{},true);e!=.None {
            problem(v,"%s: its refs do not read: %s",what,authority.error_text(e))
            return
        }
    }
    // A store nothing was written to is not made, and then no ref names anything.
    if !store_exists(sv,org,repo) {
        if len(refs.bookmarks)+len(refs.heads)>0 {problem(v,"%s: its refs name objects and its store is gone",what)}
        return
    }
    s,se:=store.open(org_store_root(sv,org,repo),sv.allocator)
    if se!=.None {
        problem(v,"%s: its store does not open: %s",what,store.error_text(se))
        return
    }
    defer store.close(&s)
    c:=Checked{s=&s,chunks=make(map[Checked_Key]Fault,context.temp_allocator),buffer=kai.scratch_make()}
    span:=kai.span_make()
    for b in refs.bookmarks {verify_ref(v,&c,&span,what,b.name,b.target)}
    for h in refs.heads {verify_ref(v,&c,&span,what,fmt.tprintf("head %s",id_text(h.key)),h.target)}
    if repo==kai.CACHE {
        keys,_:=store.ref_list(&s,CACHE_NAMESPACE,context.temp_allocator)
        for key in keys {
            if fault:=chunk_fault(&c,key.hash,true,0);fault!=.None {
                faults:=FAULTS
                problem(v,"%s key %s: object %s %s",what,key.name,id_text(key.hash),faults[fault])
            }
        }
    }
    // The store's own check, of every committed chunk of its packs.
    if result,e:=store.scrub(&s,max(i64),{read_only=true,unsealed=true});e!=.None || result.damaged>0 || result.packs_damaged>0 {
        problem(v,"%s: its store does not scrub clean: %d damaged chunks, %d packs that do not read, %s",what,result.damaged,result.packs_damaged,store.error_text(e))
    }
}

// Walks what target reaches that the refs before it did not, and says the
// first object of it that is not whole in the store.
@(private)
verify_ref :: proc(v:^Verify,c:^Checked,span:^kai.Span,what,ref:string,target:kai.Revision) {
    from:=[4]int{len(span.missing),len(span.changes),len(span.folders),len(span.files)}
    kai.span_history(c.s,span,{target})
    faults:=FAULTS
    for list,i in ([4][]store.Hash{span.missing[from[0]:],span.changes[from[1]:],span.folders[from[2]:],span.files[from[3]:]}) {
        for address in list {
            fault:=chunk_fault(c,address,true,0)
            // Its chunks are whole, and it is not the record that what names it reads.
            if i==0 && fault==.None {fault=.Unreadable}
            if fault==.None {continue}
            problem(v,"%s ref %s: object %s %s",what,ref,id_text(address),faults[fault])
            return
        }
    }
}

// What is wrong with the chunk at address, read and checked against its
// address, and when it is a node with any chunk under it.
@(private)
chunk_fault :: proc(c:^Checked,address:store.Hash,node:bool,depth:int) -> (fault:Fault) {
    key:=Checked_Key{address,node}
    if known,found:=c.chunks[key];found {return known}
    defer c.chunks[key]=fault
    if depth>store.NODE_LEVEL_MAX {return .Unreadable}
    bytes,e:=store.chunk_read(c.s,address,c.buffer)
    if e==.Missing {return .Missing}
    if e!=.None || store.address_of_bytes(bytes)!=address {return .Unreadable}
    if !node {return .None}
    n,parse_error:=store.node_parse(bytes)
    if parse_error!=.None {return .Unreadable}
    // The buffer is read into again under it.
    entries,clone_error:=slice.clone(n.entries,context.temp_allocator)
    if clone_error!=nil {return .Unreadable}
    for entry in entries {
        if under:=chunk_fault(c,entry.address,n.level>0,depth+1);under!=.None {return under}
    }
    return .None
}

// A point of the server a test stops it at.
Pause_Point :: enum u8 {
    Sweep_Roots, // a sweep read the refs of a repository and has not swept its store
    Put_End,     // a Put_End came and what its Puts wrote is not committed
    Ref_Write,   // a head or a bookmark was checked whole and is not written
    Cache_Write, // an output of a cache was checked whole and its key is not set
}

// What a test gives the server it starts (Server_Options.pauses) to stop it
// at a point and let it go on: a thread that reaches a point of armed waits
// there until the point leaves it.
Pauses :: struct {
    lock:sync.Mutex,            // of what follows
    changed:sync.Cond,
    armed:bit_set[Pause_Point],
    waiting:[Pause_Point]int,   // threads that wait at each point
}

// A server no test started pays the nil check and no more.
@(private)
pause :: #force_inline proc(sv:^Server,point:Pause_Point) {
    if p:=sv.options.pauses;p!=nil {pause_wait(p,point)}
}

@(private)
pause_wait :: proc(p:^Pauses,point:Pause_Point) {
    sync.mutex_lock(&p.lock)
    defer sync.mutex_unlock(&p.lock)
    if point not_in p.armed {return}
    p.waiting[point]+=1
    sync.cond_broadcast(&p.changed)
    for (point in p.armed) {sync.cond_wait(&p.changed,&p.lock)}
    p.waiting[point]-=1
}
