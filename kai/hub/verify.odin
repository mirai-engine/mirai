package hub

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What `kai serve --verify` checks of a server's folder, with no server
// running on it: after a death, before a start, or between two steps of a
// test. Every team is looked at, those the documents list and those a store
// is kept of. Its document decodes. The refs and the uploads of each of its
// repositories decode, listed or not: one the team took out keeps its
// documents until its store is gone, and no more is asked of it. Every
// branch and device head of a repository it lists reaches only objects its
// store holds whole, each read through by the store's reader and each chunk
// of it checked against its address (a local read checks none). Every key of
// a team's cache names an output it holds whole. And the scrub of each store,
// of what every pack committed, sealed or not, finds nothing damaged and no
// pack that does not read. It writes no chunk: a damaged one is said and left
// as it is.

Verify :: struct {
    sv:Server, // its root and its backing alone: nothing listens and no secret is read
    out:io.Writer,
    problems:int,
}

// The hex of an id, a key or a hash, in the temp allocator.
id_text :: proc(x:$T) -> string {
    v:=x
    bytes:=mem.ptr_to_bytes(&v)
    return kai.hex_text(bytes,make([]u8,2*len(bytes),context.temp_allocator))
}

// A store to check.
@(private)
Verify_Place :: struct {
    using place:Store_Place,
    objects:bool, // its refs reach only what it holds; not asked of a repository its team took out, whose store goes before its documents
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
    team:kai.Team_Id,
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
server_verify :: proc(root:string,out:io.Writer,cfg:=S3_Config{},x:=Extension{}) -> (problems:int) {
    v:=Verify{out=out}
    sv:=&v.sv
    sv.allocator,sv.root=context.allocator,root
    // What a walk of one store takes is freed before the next, and what the
    // caller keeps in its temp allocator, as the text out writes, stays.
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,sv.allocator,sv.allocator)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    // A server writes its first document on the first registration. Until
    // then its folder holds its key, and nothing to check.
    held:=false
    for part in ([2]string{"state",KEY_FILE}) {held||=os.exists(strings.concatenate({root,"/",part},context.temp_allocator))}
    if !held || !folder_init(&sv.folder,strings.concatenate({root,"/state"},context.temp_allocator),sv.allocator) {
        problem(&v,"%s holds nothing of a Kai server",root)
        return v.problems
    }
    defer folder_destroy(&sv.folder)
    sv.backing=folder_backing(&sv.folder)
    sv.options.s3=cfg
    if cfg!={} && !s3_init(&sv.s3,cfg) {problem(&v,"invalid S3 configuration")}
    if os.is_dir(pool_root(sv)) && !pool_open(sv) {problem(&v,"the store of what its repositories hold does not open: check its folder and its bucket")}
    defer pool_close(sv)
    if x.verify!=nil {x.verify(x.data,&v)}
    if sv.pool.open {
        if result,e:=store.scrub(&sv.pool.s,max(i64),{read_only=true,unsealed=true});e!=.None || result.damaged>0 || result.packs_damaged>0 {
            problem(&v,"the store of what its repositories hold does not scrub clean: %d damaged chunks, %d packs that do not read, %s",
                    result.damaged,result.packs_damaged,store.error_text(e))
        }
    }
    places:=make([dynamic]Verify_Place,sv.allocator)
    defer delete(places)
    add :: proc(places:^[dynamic]Verify_Place,team:kai.Team_Id,repo:kai.Repo_Id,objects:bool) {
        for p in places {
            if p.team==team && p.repo==repo {return}
        }
        append(places,Verify_Place{{team,repo},objects})
    }
    catalog,e:=authority.catalog_read(sv.backing)
    if e!=.None {problem(&v,"catalog: %s",authority.error_text(e))}
    google:=make(map[[32]u8]kai.Principal_Id,context.temp_allocator)
    passkeys:=make(map[string]kai.Principal_Id,context.temp_allocator)
    devices:=make(map[kai.Key]kai.Principal_Id,context.temp_allocator)
    invites:=make(map[[32]u8]authority.Invite_Scope,context.temp_allocator)
    for h in catalog.handles {
        team:=kai.Team_Id(h.owner.id)
        if h.owner.kind==.User {
            u,ue:=authority.user_read(sv.backing,kai.Principal_Id(team))
            if ue!=.None || !strings.equal_fold(u.handle,h.handle_lower) {problem(&v,"user %s: inconsistent catalog entry (%v)",h.handle_lower,ue)}
            if u.google!={} {
                if u.google in google {problem(&v,"duplicate Google identity for %s",u.handle)}
                google[u.google]=u.id
            }
            for p in u.passkeys {
                if string(p.id) in passkeys {problem(&v,"duplicate passkey for %s",u.handle)}
                passkeys[string(p.id)]=u.id
            }
            for d in u.devices {devices[d.key]=u.id}
        } else {
            o,oe:=authority.team_read(sv.backing,team)
            if oe!=.None {problem(&v,"team %s: its document does not read: %s",id_text(team),authority.error_text(oe))}
            else if !strings.equal_fold(o.handle,h.handle_lower) {problem(&v,"team %s: inconsistent catalog entry",id_text(team))}
            for i in o.invites {invites[i.hash]={.Team,h.owner.id}}
        }
        add(&places,team,kai.CACHE,true)
    }
    for r in catalog.repos {
        x,re:=authority.repo_read(sv.backing,r.repo_id)
        if re!=.None || x.owner!=r.owner || !strings.equal_fold(x.name,r.name_lower) {problem(&v,"repo %s: inconsistent catalog entry (%v)",id_text(r.repo_id),re)}
        for i in x.invites {invites[i.hash]={.Repo,([16]u8)(r.repo_id)}}
        add(&places,kai.Team_Id(r.owner.id),r.repo_id,true)
    }
    for digest,user in catalog.google_owner {
        if google[digest]!=user {problem(&v,"catalog: inconsistent Google identity of user %s",id_text(user))}
        delete_key(&google,digest)
    }
    if len(google)>0 {problem(&v,"catalog: %d Google identities missing",len(google))}
    for id,user in catalog.passkey_owner {
        if passkeys[id]!=user {problem(&v,"catalog: inconsistent passkey of user %s",id_text(user))}
        delete_key(&passkeys,id)
    }
    if len(passkeys)>0 {problem(&v,"catalog: %d passkeys missing",len(passkeys))}
    for d in catalog.devices {
        if devices[d.key]!=d.user_id {problem(&v,"catalog: inconsistent device of user %s",id_text(d.user_id))}
        delete_key(&devices,d.key)
    }
    for i in catalog.invites {
        if invites[i.code_hash]!=(authority.Invite_Scope{i.scope_kind,i.scope_id}) {problem(&v,"catalog: inconsistent invite for %s",id_text(i.scope_id))}
        delete_key(&invites,i.code_hash)
    }
    if len(devices)+len(invites)>0 {problem(&v,"catalog: %d devices and %d invites missing",len(devices),len(invites))}
    kept,ke:=authority.repos_kept(sv.backing)
    if ke!=.None {problem(&v,"repository documents do not list: %v",ke)}
    for r in kept {
        x,re:=authority.repo_read(sv.backing,r)
        add(&places,kai.Team_Id(x.owner.id),r,re!=.Missing)
    }
    stores,whole:=stores_kept(sv)
    if !whole {problem(&v,"the stores of the server do not list")}
    for p in stores {add(&places,p.team,p.repo,p.team!={})}
    for p in places {
        free_all(context.temp_allocator)
        verify_store(&v,p)
    }
    return v.problems
}

problem :: proc(v:^Verify,format:string,args:..any) {
    v.problems+=1
    fmt.wprintfln(v.out,format,..args)
}

// Checks the documents of a repository of a team and its store against its
// refs, or the store of the team's cache (kai.CACHE) against its keys.
@(private)
verify_store :: proc(v:^Verify,p:Verify_Place) {
    sv:=&v.sv
    team,repo:=p.team,p.repo
    if repo==kai.RELEASES {
        // What of it a release names, its extension checked.
        verify_objects(v,p,team_store_root(sv,team,repo),fmt.tprintf("account %s releases",id_text(team)),{})
        return
    }
    what:=repo==kai.CACHE?fmt.tprintf("team %s cache",id_text(team)):fmt.tprintf("team %s repository %s",id_text(team),id_text(repo))
    refs:authority.Refs
    solutions:[]kai.Revision
    if repo!=kai.CACHE {
        e:authority.Error
        if refs,e=authority.refs_kept(sv.backing,repo);e!=.None {problem(v,"%s: its refs do not read: %s",what,authority.error_text(e))}
        if _,ue:=authority.uploads_kept(sv.backing,repo);ue!=.None {problem(v,"%s: its uploads do not read: %s",what,authority.error_text(ue))}
        if _,ae:=authority.artifacts_kept(sv.backing,repo);ae!=.None {problem(v,"%s: its artifacts do not read: %s",what,authority.error_text(ae))}
        pe:authority.Error
        if solutions,pe=authority.proposal_tips(sv.backing,repo);pe!=.None {problem(v,"%s: its proposals do not read: %s",what,authority.error_text(pe))}
        if e!=.None || !p.objects {return}
    }
    if repo!=kai.CACHE {
        root:=team_store_root(sv,team,repo,true)
        if os.is_dir(root) {
            verify_objects(v,p,root,fmt.tprintf("%s private",what),authority.Refs{private_overlay=refs.private_overlay})
        } else if refs.private_overlay!={} {problem(v,"%s: private store is gone",what)}
        refs.private_overlay={}
    }
    // A store nothing was written to is not made, and then no ref names anything.
    if !store_exists(sv,team,repo) {
        if len(refs.branches)+len(refs.heads)+len(solutions)>0 {problem(v,"%s: its refs name objects and its store is gone",what)}
        return
    }
    verify_objects(v,p,team_store_root(sv,team,repo),what,refs,solutions)
}

@(private)
verify_objects :: proc(v:^Verify,p:Verify_Place,root,what:string,roots:authority.Refs,solutions:[]kai.Revision=nil) {
    team,repo:=p.team,p.repo
    refs:=roots
    s,se:=store.open(root,v.sv.allocator)
    if se!=.None {
        problem(v,"%s: its store does not open: %s",what,store.error_text(se))
        return
    }
    defer store.close(&s)
    if v.sv.pool.open {
        if le:=pool_lend(&v.sv,&s);le!=.None {problem(v,"%s: what it holds does not read: %s",what,store.error_text(le))}
    }
    c:=Checked{s=&s,team=team,repo=repo,buffer=kai.scratch_make()}
    c.objects,c.chunks=make(map[store.Hash]Fault,context.temp_allocator),make(map[Checked_Key]Fault,context.temp_allocator)
    span:=kai.span_make()
    oe:authority.Error
    if span.obliterated,oe=authority.refs_obliterated(&refs);oe!=.None {problem(v,"%s: %s",what,authority.error_text(oe))}
    if refs.private_overlay!={} {verify_ref(v,&c,&span,what,"overlay",refs.private_overlay)}
    for tip in solutions {verify_ref(v,&c,&span,what,"open solution",tip)}
    for b in refs.branches {verify_ref(v,&c,&span,what,b.name,b.target)}
    for h in refs.heads {verify_ref(v,&c,&span,what,fmt.tprintf("head %s",id_text(h.key)),h.target)}
    if repo==kai.CACHE {
        keys,le:=store.cache_refs(&s,{CACHE_NAMESPACE,SHADER_NAMESPACE})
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
    from:=[4]int{len(span.missing),len(span.commits),len(span.folders),len(span.files)}
    kai.span_history(c.s,span,{target})
    first:store.Hash
    worst:Fault
    more:=0
    for list,i in ([4][]store.Hash{span.missing[from[0]:],span.commits[from[1]:],span.folders[from[2]:],span.files[from[3]:]}) {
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
    Ref_Write,   // a head or a branch was checked whole and is not written
    Cache_Write, // an output of a cache was checked whole and its key is not set
    Event_Send,  // a watcher's thread took events of its outbox and has sent none of them
    Read_Serve,  // a reader of a connection took a Get and has sent nothing of its answer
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

// Whoever of the server reaches point from now on waits there.
pause_arm :: proc(p:^Pauses,point:Pause_Point) {
    sync.mutex_lock(&p.lock)
    p.armed+={point}
    sync.mutex_unlock(&p.lock)
}

// Waits until a thread of the server waits at point; false after five seconds.
pause_reached :: proc(p:^Pauses,point:Pause_Point) -> bool {
    sync.mutex_lock(&p.lock)
    defer sync.mutex_unlock(&p.lock)
    started:=time.tick_now()
    for p.waiting[point]==0 {
        left:=5*time.Second-time.tick_since(started)
        if left<=0 {return false}
        sync.cond_wait_with_timeout(&p.changed,&p.lock,left)
    }
    return true
}

// Lets go on whoever waits at point, and whoever reaches it later.
pause_release :: proc(p:^Pauses,point:Pause_Point) {
    sync.mutex_lock(&p.lock)
    p.armed-={point}
    sync.cond_broadcast(&p.changed)
    sync.mutex_unlock(&p.lock)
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

