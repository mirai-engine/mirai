package hub

import "core:crypto"
import "core:fmt"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:store"

// A server that follows another (serve --replica-of): a live copy of all it
// keeps, for reads and as its backup. It proves the other's operator's
// secret (Orgs_List), which lets its connection read every org whole and
// hear whenever any org or the refs of any repository move (a Watch of no
// org); at each, and in whole rounds as it connects and every
// REPLICA_ROUND_SECONDS, it takes the org's document, then for each
// repository the history and files its refs reach, and writes its refs
// only once its store holds whole what they name, so its folder passes a
// check (server_verify) at any moment. It serves reads as any server does and
// refuses every write with Read_Only, naming the server it follows. Started
// again without --replica-of, its folder is a server's like any other: it
// takes writes from then on. The org's cache and log are not followed: the
// cache is derived and the log is the followed server's record.

REPLICA_ROUND_SECONDS :: 600 // a whole round between events, for what moved with none
REPLICA_WAIT_MIN :: 1*time.Second // after the followed server went away, before it is dialled again
REPLICA_WAIT_MAX :: 30*time.Second // what that wait doubles up to while it stays away

// The orgs this server keeps, to who proves its operator's secret: from then
// on the connection is a server that follows this one (Caller.replica).
@(private)
request_orgs_list :: proc(se:^Caller,id:u32,r:^kai.Reader) -> bool {
    sv:=se.sv
    operator:=kai.read_value(r,[32]u8)
    defer crypto.zero_explicit(&operator,size_of(operator))
    if !whole(r) {return false}
    if crypto.compare_constant_time(operator[:],sv.operator[:])!=1 {
        return refuse(se,id,.Unauthorized,"a server follows this one with the operator's secret it printed: ask who runs it")
    }
    orgs,e:=authority.orgs_list(sv.backing)
    if e!=.None {return settle(se,id,e)}
    if len(orgs)>int(max(u16)) {return refuse(se,id,.Full,"this server keeps more orgs than one answer names")}
    se.replica=true
    caller_admit(se,false)
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u16le(len(orgs)))
    for org in orgs {kai.write_value(&w,org)}
    if w.failed {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
    return answer(se,id,w.data[:])
}

// What a replica refuses: every request that would change what it keeps,
// with the server it follows, which takes them. refused: it answered, and
// served is what request returns. A Put is read whole and dropped, and its
// Put_End refused, as a push expects of a Put that is not kept.
@(private)
replica_refuses :: proc(se:^Caller,kind:kai.Msg,id:u32,org:kai.Org_Id,r:^kai.Reader) -> (served,refused:bool) {
    #partial switch kind {
    case .Put:
        repo:=kai.read_value(r,kai.Repo_Id)
        if r.short || se.put_open && (org!=se.put_org || repo!=se.put_repo) {return false,true}
        se.put_org,se.put_repo,se.put_open=org,repo,true
        return kai.chunks_skip(r),true
    case .Put_End:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) || se.put_open && (org!=se.put_org || repo!=se.put_repo) {return false,true}
        se.put_open=false
    case .Org_Create,.Member_Set,.Member_Remove,.Repo_Set,.Repo_Remove,.Invite_Make,.Invite_Redeem,.Invite_Drop,.Token_Make,.Token_Drop,
         .Head_Set,.Bookmark_Move,.Hold_Set,.Hold_Drop,.Cache_Put,.Obliterate,.Org_Policy,.Cache_Purge:
    case: return false,false
    }
    why:=fmt.tprintf("this server follows %s, which takes every change: point the org at that one, or have who runs them promote this one",se.sv.options.replica_of)
    return refuse(se,id,.Read_Only,why),true
}

// Follows options.replica_of until the server stops, dialling it again after
// a wait that doubles while it stays away.
@(private)
replica_run :: proc(sv:^Server) {
    defer kai.thread_end()
    wait:=REPLICA_WAIT_MIN
    for !sync.atomic_load(&sv.stopping) {
        free_all(context.temp_allocator)
        if replica_follow(sv) {wait=REPLICA_WAIT_MIN}
        for waited:=time.Duration(0);waited<wait && !sync.atomic_load(&sv.stopping);waited+=RECEIVE_SLICE {time.sleep(RECEIVE_SLICE)}
        wait=min(2*wait,REPLICA_WAIT_MAX)
    }
}

// One connection to the server followed, until it ends: whole rounds, and
// between them what each event names. followed: a round ended whole.
@(private)
replica_follow :: proc(sv:^Server) -> (followed:bool) {
    l:remote.Session
    if remote.session_open(&l,sv.options.replica_of,sv.identity,&sv.stopping,sv.allocator)!=.None {return}
    defer remote.session_close(&l)
    // Watched before the round, so what moves while it runs is heard.
    if _,e:=remote.orgs_list(&l,sv.options.replica_operator);e!=.None || remote.watch(&l,{})!=.None {return}
    for !sync.atomic_load(&sv.stopping) {
        free_all(context.temp_allocator)
        orgs,e:=remote.orgs_list(&l,sv.options.replica_operator)
        if e!=.None {return}
        for org in orgs {
            if replica_lost(replica_org(sv,&l,org)) {return}
        }
        followed=true
        sync.atomic_add(&sv.replica_rounds,1)
        began:=time.tick_now()
        events: for time.tick_since(began)<REPLICA_ROUND_SECONDS*time.Second {
            free_all(context.temp_allocator)
            event,ee:=remote.event_wait(&l,time.Second)
            if ee!=.None || sync.atomic_load(&sv.stopping) {return}
            #partial switch event.kind {
            case .None: if event.lost {break events}
            case .Org: if replica_lost(replica_org(sv,&l,event.org)) {return}
            case .Refs: if replica_lost(replica_repo(sv,&l,event.org,event.repo)) {return}
            }
        }
    }
    return
}

// Whether e ended the connection to the server followed. What it refused, or
// what this server could not write, waits for the next round.
@(private)
replica_lost :: proc(e:kai.Error) -> bool {
    return e==.Unreachable || e==.Corrupt || e==.Out_Of_Memory || e==.Version
}

// Takes an org's document, lets go of what it lists no more and takes each
// repository it lists.
@(private)
replica_org :: proc(sv:^Server,l:^remote.Session,org:kai.Org_Id) -> kai.Error {
    o,doc:=remote.org_read(l,org) or_return
    changed,me:=authority.org_mirror(sv.backing,org,doc)
    if me!=.None {return .Io}
    if changed {server_event(sv,org,.Org,{})}
    for repo in repos_held(sv,org) {
        if _,listed:=authority.org_repo(&o,repo);!listed {repo_drop(sv,org,repo)}
    }
    for x in o.repos {
        if e:=replica_repo(sv,l,org,x.id);replica_lost(e) {return e}
    }
    return .None
}

// Takes the refs of a repository and, before it keeps them, all their
// bookmarks and heads reach that its store does not hold whole: the history,
// then its files.
@(private)
replica_repo :: proc(sv:^Server,l:^remote.Session,org:kai.Org_Id,repo:kai.Repo_Id) -> kai.Error {
    refs,doc:=remote.refs_read(l,org,repo) or_return
    k,refusal:=store_take(sv,org,repo)
    if k==nil {return refusal==.Failed?.Io:.Missing}
    defer store_done(sv,k)
    s:=&k.s
    // What the refs kept here name is whole already.
    known:=make([dynamic]kai.Revision,context.temp_allocator)
    if held,he:=authority.refs_kept(sv.backing,org,repo);he==.None {
        for x in held.bookmarks {append(&known,x.target)}
        for x in held.heads {append(&known,x.target)}
    }
    gone,ge:=authority.refs_obliterated(&refs)
    if ge!=.None {return .Out_Of_Memory}
    targets:=make([dynamic]kai.Revision,context.temp_allocator)
    for x in refs.bookmarks {append(&targets,x.target)}
    for x in refs.heads {append(&targets,x.target)}
    scratch:=kai.scratch_make()
    for target in targets {
        if lacking,e:=kai.history_lacking(s,known[:],target,gone);e==.None && lacking==0 {continue}
        remote.pull_graph(l,s,org,repo,target,known[:]) or_return
        span:=kai.span_make()
        span.obliterated=gone
        kai.span_skip(s,&span,known[:])
        kai.span_history(s,&span,{target})
        if len(span.missing)>0 {return .Missing}
        files:=make([dynamic]store.Hash,context.temp_allocator)
        for a in span.files {
            if !kai.object_whole(s,a,scratch) {append(&files,a)}
        }
        remote.fetch_objects(l,s,org,repo,files[:]) or_return
        if lacking,e:=kai.history_lacking(s,known[:],target,gone);e!=.None || lacking>0 {return .Missing}
        append(&known,target)
    }
    if store.commit(s)!=.None {return .Io}
    changed,me:=authority.refs_mirror(sv.backing,org,repo,doc)
    if me!=.None {return .Io}
    if changed {
        if len(gone)>0 {
            swept:Swept
            sweep_repo(sv,k,org,repo,time.now(),&swept,true)
        }
        server_event(sv,org,.Refs,repo)
    }
    return .None
}
