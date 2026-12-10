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
// test. Every org is looked at, those the documents list and those a store
// is kept of. Its document decodes. The refs and the uploads of each of its
// repositories decode, listed or not: one the org took out keeps its
// documents until its store is gone, and no more is asked of it. Every
// bookmark and device head of a repository it lists reaches only objects its
// store holds whole, each read through by the store's reader and each chunk
// of it checked against its address (a local read checks none). Every key of
// an org's cache names an output it holds whole. And the scrub of each store,
// of what every pack committed, sealed or not, finds nothing damaged and no
// pack that does not read. It writes no chunk: a damaged one is said and left
// as it is.

@(private)
Verify :: struct {
    sv:Server, // its root and its backing alone: nothing listens and no secret is read
    out:io.Writer,
    problems:int,
    pins:[dynamic]Verify_Pin, // what the mounts its refs reach pin, checked once every store was
}

// A revision of another repository of an org that a mount of a repository pins.
@(private)
Verify_Pin :: struct {
    org:kai.Org_Id,
    from:kai.Repo_Id,
    pin:kai.Mount_Pin,
}

// A store to check.
@(private)
Verify_Place :: struct {
    using place:Store_Place,
    objects:bool, // its refs reach only what it holds; not asked of a repository its org took out, whose store goes before its documents
}

// What is wrong with an object, or with a chunk of it.
@(private)
Fault :: enum u8 {None,Missing,Unreadable}

@(private)
FAULTS :: [Fault]string{.None="",.Missing="is missing",.Unreadable="does not read"}

// What was looked at so far of one store.
@(private)
Checked :: struct {
    s:^store.Store,
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    objects:map[store.Hash]Fault,
    chunks:map[Checked_Key]Fault, // a node stands for all under it
    buffer:[]u8, // store.CHUNK_MAX bytes
}

// A chunk by what it was read as, LEAF or a node of a level: the same bytes
// are a leaf of one object and a node of another, and each is its own check.
@(private)
Checked_Key :: struct {address:store.Hash,level:i8}

@(private) LEAF :: -1

// Writes one line to out for each problem of the server's folder at root and
// counts them. A ref is charged with what the refs before it did not reach:
// its line names the first object of it that is missing or does not read, and
// says how many more are not whole.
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
    // A server writes its first document when its first org is made: until
    // then its folder holds its key and its own store, and nothing to check.
    held:=false
    for part in ([3]string{"state","server",KEY_FILE}) {held||=os.exists(strings.concatenate({root,"/",part},context.temp_allocator))}
    if !held || !folder_init(&sv.folder,strings.concatenate({root,"/state"},context.temp_allocator),sv.allocator) {
        problem(&v,"%s holds nothing of a Kai server",root)
        return v.problems
    }
    defer folder_destroy(&sv.folder)
    sv.backing=folder_backing(&sv.folder)
    places:=make([dynamic]Verify_Place,sv.allocator)
    defer delete(places)
    add :: proc(places:^[dynamic]Verify_Place,org:kai.Org_Id,repo:kai.Repo_Id,objects:bool) {
        for p in places {
            if p.org==org && p.repo==repo {return}
        }
        append(places,Verify_Place{{org,repo},objects})
    }
    listed,e:=authority.orgs_list(sv.backing)
    if e!=.None {problem(&v,"the orgs of the server do not list: %s",authority.error_text(e))}
    stores,whole:=stores_kept(sv)
    if !whole {problem(&v,"the stores of the server do not list")}
    orgs:=make([dynamic]kai.Org_Id,context.temp_allocator)
    append(&orgs,..listed)
    for s in stores {
        if !slice.contains(orgs[:],s.org) {append(&orgs,s.org)}
    }
    for org in orgs {
        // An org whose document is gone or does not decode still has all that is kept of it checked.
        o,oe:=authority.org_read(sv.backing,org)
        if oe!=.None {problem(&v,"org %s: its document does not read: %s",id_text(org),authority.error_text(oe))}
        for r in o.repos {add(&places,org,r.id,true)}
        kept,ke:=authority.repos_kept(sv.backing,org)
        if ke!=.None {problem(&v,"org %s: the documents of its repositories do not list: %s",id_text(org),authority.error_text(ke))}
        // What the org does not list it took out, unless nothing says what it lists.
        for r in kept {add(&places,org,r,oe!=.None)}
        for s in stores {
            if s.org==org && s.repo!=kai.CACHE {add(&places,org,s.repo,oe!=.None)}
        }
        add(&places,org,kai.CACHE,true)
    }
    v.pins=make([dynamic]Verify_Pin,sv.allocator)
    defer delete(v.pins)
    for p in places {
        free_all(context.temp_allocator)
        verify_store(&v,p)
    }
    verify_pins(&v)
    return v.problems
}

// Checks that the store of each mounted repository holds whole the history
// of each revision a mount pins.
@(private)
verify_pins :: proc(v:^Verify) {
    slice.sort_by(v.pins[:],proc(a,b:Verify_Pin) -> bool {
        a,b:=a,b
        return mem.compare(mem.ptr_to_bytes(&a.org),mem.ptr_to_bytes(&b.org)) <0 || a.org==b.org && mem.compare(mem.ptr_to_bytes(&a.pin.repo),mem.ptr_to_bytes(&b.pin.repo))<0
    })
    for i:=0;i<len(v.pins); {
        j:=i
        for j<len(v.pins) && v.pins[j].org==v.pins[i].org && v.pins[j].pin.repo==v.pins[i].pin.repo {j+=1}
        free_all(context.temp_allocator)
        verify_mounted(v,v.pins[i:j])
        i=j
    }
}

@(private)
verify_mounted :: proc(v:^Verify,pins:[]Verify_Pin) {
    org,repo:=pins[0].org,pins[0].pin.repo
    s:store.Store
    opened:=store_exists(&v.sv,org,repo)
    if opened {
        e:store.Error
        s,e=store.open(org_store_root(&v.sv,org,repo),v.sv.allocator)
        opened=e==.None
    }
    defer if opened {store.close(&s)}
    refs,re:=authority.refs_kept(v.sv.backing,org,repo)
    gone:[]store.Hash
    if re==.None {gone,_=authority.refs_obliterated(&refs)}
    for p in pins {
        lacking:=!opened
        if opened {
            span:=kai.span_make()
            span.obliterated=gone
            kai.span_history(&s,&span,{p.pin.revision})
            lacking=len(span.missing)>0
        }
        if lacking {problem(v,"org %s repository %s mounts repository %s at %s, which its store does not hold whole",id_text(org),id_text(p.from),id_text(repo),id_text(p.pin.revision))}
    }
}

@(private)
problem :: proc(v:^Verify,format:string,args:..any) {
    v.problems+=1
    fmt.wprintfln(v.out,format,..args)
}

// Checks the documents of a repository of an org and its store against its
// refs, or the store of the org's cache (kai.CACHE) against its keys.
@(private)
verify_store :: proc(v:^Verify,p:Verify_Place) {
    sv:=&v.sv
    org,repo:=p.org,p.repo
    what:=repo==kai.CACHE?fmt.tprintf("org %s cache",id_text(org)):fmt.tprintf("org %s repository %s",id_text(org),id_text(repo))
    refs:authority.Refs
    if repo!=kai.CACHE {
        e:authority.Error
        if refs,e=authority.refs_kept(sv.backing,org,repo);e!=.None {problem(v,"%s: its refs do not read: %s",what,authority.error_text(e))}
        if _,ue:=authority.uploads_kept(sv.backing,org,repo);ue!=.None {problem(v,"%s: its uploads do not read: %s",what,authority.error_text(ue))}
        if e!=.None || !p.objects {return}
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
    c:=Checked{s=&s,org=org,repo=repo,buffer=kai.scratch_make()}
    c.objects,c.chunks=make(map[store.Hash]Fault,context.temp_allocator),make(map[Checked_Key]Fault,context.temp_allocator)
    span:=kai.span_make()
    oe:authority.Error
    if span.obliterated,oe=authority.refs_obliterated(&refs);oe!=.None {problem(v,"%s: %s",what,authority.error_text(oe))}
    for b in refs.bookmarks {verify_ref(v,&c,&span,what,b.name,b.target)}
    for h in refs.heads {verify_ref(v,&c,&span,what,fmt.tprintf("head %s",id_text(h.key)),h.target)}
    if repo==kai.CACHE {
        keys,le:=store.ref_list(&s,CACHE_NAMESPACE,context.temp_allocator)
        if le!=.None {problem(v,"%s: its keys do not list: %s",what,store.error_text(le))}
        for key in keys {
            if fault:=object_fault(&c,key.hash);fault!=.None {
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
// first object of it that is not whole in the store and how many more.
@(private)
verify_ref :: proc(v:^Verify,c:^Checked,span:^kai.Span,what,ref:string,target:kai.Revision) {
    from:=[4]int{len(span.missing),len(span.changes),len(span.folders),len(span.files)}
    pinned:=len(span.mounts)
    kai.span_history(c.s,span,{target})
    // What each mount pins, a revision of another repository, is checked in
    // that repository's store once every store was (verify_pins).
    for pin in span.mounts[pinned:] {append(&v.pins,Verify_Pin{c.org,c.repo,pin})}
    first:store.Hash
    worst:Fault
    more:=0
    for list,i in ([4][]store.Hash{span.missing[from[0]:],span.changes[from[1]:],span.folders[from[2]:],span.files[from[3]:]}) {
        for address in list {
            fault:=object_fault(c,address)
            // It is an object, and not the record that what names it reads.
            if i==0 && fault==.None {fault=.Unreadable}
            if fault==.None {continue}
            if worst==.None {first,worst=address,fault} else {more+=1}
        }
    }
    if worst==.None {return}
    faults:=FAULTS
    rest:=more>0?fmt.tprintf(", and %d more it reaches are not whole",more):""
    problem(v,"%s ref %s: object %s %s%s",what,ref,id_text(first),faults[worst],rest)
}

@(private)
fault_of :: proc(e:store.Error) -> Fault {return e==.Missing?.Missing:.Unreadable}

// What is wrong with the object at address. The store's reader says whether
// it is one, reading it through: the level of each node, the bytes each entry
// declares, the groups of its root. It checks no chunk against its address,
// which chunk_fault then does.
@(private)
object_fault :: proc(c:^Checked,address:store.Hash) -> (fault:Fault) {
    if known,found:=c.objects[address];found {return known}
    defer c.objects[address]=fault
    o,e:=store.object_open(c.s,address)
    if e!=.None {return fault_of(e)}
    defer store.object_close(&o)
    size:=store.object_size(&o)
    for at:=u64(0);at<size;at+=u64(len(c.buffer)) {
        if re:=store.object_read(&o,at,c.buffer[:min(size-at,u64(len(c.buffer)))]);re!=.None {return fault_of(re)}
    }
    return chunk_fault(c,address,o.root.level)
}

// What is wrong with the chunk at address, read and checked against its
// address, and when it is a node (level 0 and up, else LEAF) with any chunk
// under it. The level a node says goes down to its children, so the walk ends
// at the leaves of any tree.
@(private)
chunk_fault :: proc(c:^Checked,address:store.Hash,level:int) -> (fault:Fault) {
    key:=Checked_Key{address,i8(level)}
    if known,found:=c.chunks[key];found {return known}
    defer c.chunks[key]=fault
    bytes,e:=store.chunk_read(c.s,address,c.buffer)
    if e!=.None {return fault_of(e)}
    if store.address_of_bytes(bytes)!=address {return .Unreadable}
    if level==LEAF {return .None}
    n,parse_error:=store.node_parse(bytes)
    if parse_error!=.None || n.level!=level {return .Unreadable}
    // The buffer is read into again under it.
    entries,clone_error:=slice.clone(n.entries,context.temp_allocator)
    if clone_error!=nil {return .Unreadable}
    for entry in entries {
        if under:=chunk_fault(c,entry.address,level-1);under!=.None {return under}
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
// there until the point leaves it, or the server stops.
Pauses :: struct {
    lock:sync.Mutex,            // of what follows
    changed:sync.Cond,
    armed:bit_set[Pause_Point],
    waiting:[Pause_Point]int,   // threads that wait at each point
}

// Nothing in a server no test built.
@(private)
pause :: #force_inline proc(sv:^Server,point:Pause_Point) {
    when ODIN_TEST {
        if p:=sv.options.pauses[0];p!=nil {pause_wait(sv,p,point)}
    }
}

@(private)
pause_wait :: proc(sv:^Server,p:^Pauses,point:Pause_Point) {
    sync.mutex_lock(&p.lock)
    defer sync.mutex_unlock(&p.lock)
    if point not_in p.armed {return}
    p.waiting[point]+=1
    sync.cond_broadcast(&p.changed)
    for (point in p.armed) && !sync.atomic_load(&sv.stopping) {sync.cond_wait(&p.changed,&p.lock)}
    p.waiting[point]-=1
}

// A server that stops lets go on whoever waits at a point: its threads end
// though the test that armed one never released it. After stopping is set.
@(private)
pause_stop :: proc(sv:^Server) {
    when ODIN_TEST {
        if p:=sv.options.pauses[0];p!=nil {
            sync.mutex_lock(&p.lock)
            sync.cond_broadcast(&p.changed)
            sync.mutex_unlock(&p.lock)
        }
    }
}
