package editor

import "base:runtime"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

// What keeps the Kai views fresh without polling: one thread, owned by the
// team (Kai_Team.watch) and stopped with it, with a remote.Team of its own on
// the editor's store. It reads every org of the machine, and the refs of each
// of its repositories, from their servers when it starts and when asked
// (Refresh, a write of the team, a job that ended), and holds a watching
// session to the org of the open project (with none, the machine's first
// org): a moved ref, lock or member list is
// read again as it moves, and what a member sends this device (a note) goes
// to the frames. It also tells that server when this machine holds the files
// of the open project's main whole, and serves them to the members the
// server then introduces while they download it (remote.Peers): their
// downloads take from this machine what its link carries and the rest from
// the server. And it backs up the newest commit of the open project on that
// server, on a thread of its own, whenever the server lacks it: after a
// commit, when the server answers again, when a job with the server ended.
// A server that does not answer is offline, and the thread
// asks it again after KAI_RETRY_MIN, doubling up to KAI_RETRY_MAX. What it
// reads of orgs and refs goes to the store, where the views read it; the
// status of each server, the locks of the open project's repository and the
// notes are here, under the lock; moved tells the frames to read again.

KAI_WATCH_SLICE :: 250*time.Millisecond // a wait of the thread between looks at what the frames asked
KAI_RETRY_MIN :: 1*time.Second
KAI_RETRY_MAX :: 60*time.Second
KAI_ORGS :: 32  // orgs whose server status is kept
KAI_NOTES :: 16 // notes kept until a frame takes them; past it the oldest goes
KAI_HOST :: 128 // bytes of a server's host:port
KAI_ROOT :: 1024 // bytes of the open project's folder

// Whether the newest commit of the open project is on its org's server.
Kai_Backup_State :: enum u8 {
    None,    // it is, or there is nothing to back up
    Running, // it goes up now
    Waiting, // the server did not take it: it goes up when the server answers
}

// One backup, on a thread of its own.
Kai_Backup :: struct {
    thread:^thread.Thread,
    s:^store.Store,
    link:remote.Link,
    revision:vcs.Revision,
    cancel:bool,    // atomic
    ended:bool,     // atomic: its thread returned, setting it last
    progress:remote.Progress,
    failed:bool,
    why:[KAI_TEXT]u8,
    why_length:int,
    wake:^sync.Sema,
}

Kai_Server_State :: enum u8 {
    Unknown,   // not asked since the editor started
    Connected, // it answered last
    Offline,   // it did not: what needs no server goes on
}

// The server of an org, as the thread found it last.
Kai_Server :: struct {
    org:vcs.Org_Id,
    state:Kai_Server_State,
    host:[KAI_HOST]u8,
    host_length:int,
    answered:i64,     // unix ns of its last answer; 0 when none since the editor started
    watching:bool,    // the thread holds a watching session to it
    why:[KAI_TEXT]u8, // why it is offline, or what it refused
    why_length:int,
}

// What a member sent this device through the server of an org.
Kai_Note :: struct {
    org:vcs.Org_Id,
    from:vcs.Key,
    bytes:[vcs.NOTE_MAX]u8,
    length:int,
}

Kai_Watch :: struct {
    thread:^thread.Thread,
    s:^store.Store,
    stop:bool,          // atomic: every wait of the thread ends
    wake:sync.Sema,
    moved:u64,          // atomic: moves whenever what the views read changed
    busy:bool,          // atomic: a job moves with the server, so no backup starts and the one that runs ends
    backup:Kai_Backup,  // the thread's
    lock:sync.Mutex,    // of what follows
    asked:bool,         // a read of every org, asked by a frame
    target:remote.Link, // the org and repository of the open project; zero: none
    root:[KAI_ROOT]u8,  // the open project's folder
    root_length:int,
    peers:remote.Peers, // met and sent are read by any thread
    backup_asked:bool,  // a look at whether the newest commit is on the server, asked by a frame
    backup_state:Kai_Backup_State,
    backup_why:[KAI_TEXT]u8,
    backup_why_length:int,
    servers:[KAI_ORGS]Kai_Server,
    server_count:int,
    locks_arena:vmem.Arena,
    locks:[]ka.Lock_View, // of locks_of's repository, in locks_arena
    locks_of:remote.Link,
    locks_stale:bool,     // its server did not answer since: the locks are as it said last
    notes:[KAI_NOTES]Kai_Note,
    note_count:int,
}

// Starts the thread on the store s: false when no thread could start.
kai_watch_start :: proc(w:^Kai_Watch,s:^store.Store) -> bool {
    if w.thread!=nil {return true}
    w.s=s
    sync.atomic_store(&w.stop,false)
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    w.thread=thread.create_and_start_with_poly_data(w,kai_watch_run,c)
    return w.thread!=nil
}

// Stops the thread and frees what it kept.
kai_watch_stop :: proc(w:^Kai_Watch) {
    if w.thread!=nil {
        sync.atomic_store(&w.stop,true)
        sync.sema_post(&w.wake)
        thread.join(w.thread)
        thread.destroy(w.thread)
        w.thread=nil
    }
    vmem.arena_destroy(&w.locks_arena)
    w.locks,w.locks_of,w.locks_stale=nil,{},false
    w.server_count,w.note_count=0,0
}

// Asks the thread to read every org again now.
kai_watch_ask :: proc(w:^Kai_Watch) {
    if w.thread==nil {return}
    sync.mutex_lock(&w.lock)
    w.asked=true
    sync.mutex_unlock(&w.lock)
    sync.sema_post(&w.wake)
}

// Names what the thread watches: the org and repository of the open project,
// zero for none, and the project's folder.
kai_watch_target :: proc(w:^Kai_Watch,link:remote.Link,root:string) {
    if w.thread==nil {return}
    sync.mutex_lock(&w.lock)
    changed:=w.target!=link
    w.target=link
    w.root_length=len(root)<=KAI_ROOT?copy(w.root[:],root):0
    sync.mutex_unlock(&w.lock)
    if changed {sync.sema_post(&w.wake)}
}

// Asks the thread to back up the newest commit of the open project when its
// org's server lacks it: what follows every operation of the workspace.
kai_watch_backup_ask :: proc(w:^Kai_Watch) {
    if w.thread==nil {return}
    sync.mutex_lock(&w.lock)
    w.backup_asked=true
    sync.mutex_unlock(&w.lock)
    sync.sema_post(&w.wake)
}

// Says a job moves with the server, or ended: a publish sends what a backup
// would, so the backup that runs ends and none starts meanwhile.
kai_watch_busy :: proc(w:^Kai_Watch,busy:bool) {
    sync.atomic_store(&w.busy,busy)
    if busy {sync.atomic_store(&w.backup.cancel,true)}
}

// Whether the newest commit of the open project is on its org's server, how
// many bytes of it went up so far and why it waits, in the temp allocator.
kai_watch_backup :: proc(w:^Kai_Watch) -> (state:Kai_Backup_State,bytes:i64,why:string) {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    return w.backup_state,sync.atomic_load(&w.backup.progress.bytes),strings.clone(string(w.backup_why[:w.backup_why_length]),context.temp_allocator)
}

// The server of org as the thread found it last; ok false when it was never asked.
kai_watch_server :: proc(w:^Kai_Watch,org:vcs.Org_Id) -> (server:Kai_Server,ok:bool) {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    for &x in w.servers[:w.server_count] {
        if x.org==org {return x,true}
    }
    return
}

// Takes the notes that came, oldest first, into out: how many.
kai_watch_notes_take :: proc(w:^Kai_Watch,out:[]Kai_Note) -> (n:int) {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    n=min(len(out),w.note_count)
    copy(out,w.notes[:n])
    copy(w.notes[:],w.notes[n:w.note_count])
    w.note_count-=n
    return
}

// The locks of the repository of link, copied into allocator, and whether
// they are as its server said last; none while the thread read none of it.
kai_watch_locks :: proc(w:^Kai_Watch,link:remote.Link,allocator:=context.temp_allocator) -> (locks:[]ka.Lock_View,stale:bool) {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    if link=={} || w.locks_of!=link {return nil,false}
    locks=make([]ka.Lock_View,len(w.locks),allocator)
    for x,i in w.locks {locks[i]={path=strings.clone(x.path,allocator),holder=strings.clone(x.holder,allocator),mine=x.mine,expires=x.expires}}
    return locks,w.locks_stale
}

// Sets the locks of link's repository to list, as this editor just read them.
kai_watch_locks_set :: proc(w:^Kai_Watch,link:remote.Link,list:[]ka.Lock_View) {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    kai_watch_locks_keep(w,link,list)
}

@(private="file")
kai_watch_locks_keep :: proc(w:^Kai_Watch,link:remote.Link,list:[]ka.Lock_View) {
    vmem.arena_destroy(&w.locks_arena)
    w.locks,w.locks_of,w.locks_stale=nil,link,false
    if vmem.arena_init_growing(&w.locks_arena)!=nil {return}
    a:=vmem.arena_allocator(&w.locks_arena)
    kept:=make([]ka.Lock_View,len(list),a)
    for x,i in list {kept[i]={path=strings.clone(x.path,a),holder=strings.clone(x.holder,a),mine=x.mine,expires=x.expires}}
    w.locks=kept
}

@(private="file")
kai_watch_run :: proc(w:^Kai_Watch) {
    defer vcs.thread_end()
    team:remote.Team
    if remote.team_open(&team,w.s)!=.None {
        for !sync.atomic_load(&w.stop) {sync.sema_wait(&w.wake)}
        return
    }
    defer remote.team_close(&team)
    watching:remote.Session
    defer remote.session_close(&watching)
    peers:=&w.peers
    remote.peers_init(peers,w.s,team.identity,runtime.heap_allocator())
    defer remote.peers_stop(peers)
    told:Kai_Held
    defer if b:=&w.backup;b.thread!=nil {
        sync.atomic_store(&b.cancel,true)
        thread.join(b.thread)
        thread.destroy(b.thread)
        b.thread=nil
    }
    target:remote.Link
    backoff:=KAI_RETRY_MIN
    scheduled,at:=true,time.tick_now() // the next read of every org, when scheduled
    for !sync.atomic_load(&w.stop) {
        defer free_all(context.temp_allocator)
        sync.mutex_lock(&w.lock)
        asked,next,backup_asked:=w.asked,w.target,w.backup_asked
        w.asked,w.backup_asked=false,false
        root:=strings.clone(string(w.root[:w.root_length]),context.temp_allocator)
        sync.mutex_unlock(&w.lock)
        if b:=&w.backup;b.thread!=nil && sync.atomic_load(&b.ended) {
            thread.join(b.thread)
            thread.destroy(b.thread)
            b.thread=nil
            kai_watch_backup_said(w,b.failed?.Waiting:.None,string(b.why[:b.why_length]))
            // A commit made while it ran is looked at now.
            backup_asked=true
        }
        if next!=target {
            remote.session_close(&watching)
            kai_watch_watching(w,target.org,false)
            target=next
            asked=true
        }
        if asked {scheduled,at,backoff=true,time.tick_now(),KAI_RETRY_MIN}
        if scheduled && time.tick_diff(at,time.tick_now())>=0 {
            scheduled=false
            if kai_watch_sync(w,&team,target,&watching) || target.org!={} && watching.c==nil {
                scheduled,at=true,time.tick_add(time.tick_now(),backoff)
                backoff=min(2*backoff,KAI_RETRY_MAX)
            } else {
                backoff=KAI_RETRY_MIN
            }
            kai_watch_hold(&team,target,&watching,peers,&told,false)
            backup_asked=true
            sync.atomic_add(&w.moved,1)
        }
        if backup_asked && w.backup.thread==nil {kai_watch_backup_start(w,&team,root)}
        if watching.c!=nil {
            event,e:=remote.event_wait(&watching,KAI_WATCH_SLICE)
            if sync.atomic_load(&w.stop) {break}
            if e!=.None {
                kai_watch_offline(w,target.org,remote.session_why(&watching,e))
                remote.session_close(&watching)
                scheduled,at=true,time.tick_add(time.tick_now(),backoff)
                backoff=min(2*backoff,KAI_RETRY_MAX)
                sync.atomic_add(&w.moved,1)
            } else if event.kind==.Meet {
                // The meeting took the port the server knew: the next is named.
                if event.meet.repo==target.repo && event.meet.revision==told.revision {remote.peers_meet(peers,target.org,event.meet)}
                kai_watch_hold(&team,target,&watching,peers,&told,true)
            } else if event.kind!=.None {
                kai_watch_event(w,&team,target,&event)
                if event.kind==.Refs {kai_watch_hold(&team,target,&watching,peers,&told,false)}
                sync.atomic_add(&w.moved,1)
            }
            // An event that came while the server answered a request was read by nobody: all is read again.
            if watching.skipped>0 {
                watching.skipped=0
                scheduled,at=true,time.tick_now()
            }
            continue
        }
        wait:=KAI_RETRY_MAX
        if scheduled {wait=max(time.tick_diff(time.tick_now(),at),0)}
        sync.sema_wait_with_timeout(&w.wake,wait)
    }
}

// Starts the backup of the newest commit of the project at root when its
// org's server, as it said last, lacks it.
@(private="file")
kai_watch_backup_start :: proc(w:^Kai_Watch,team:^remote.Team,root:string) {
    if root=="" || sync.atomic_load(&w.busy) {return}
    l,revision,any:=ka.backup_pending(w.s,team,root)
    if !any {
        kai_watch_backup_said(w,.None,"")
        return
    }
    if server,known:=kai_watch_server(w,l.org);known && server.state==.Offline {
        kai_watch_backup_said(w,.Waiting,"the org's server does not answer: the commit goes up when it does")
        return
    }
    b:=&w.backup
    b^={s=w.s,link=l,revision=revision,wake=&w.wake}
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    b.thread=thread.create_and_start_with_poly_data(b,kai_backup_run,c)
    if b.thread==nil {
        kai_watch_backup_said(w,.Waiting,"no thread could start: memory ran out")
        return
    }
    // A job that began as it started sends the same: it ends.
    if sync.atomic_load(&w.busy) {sync.atomic_store(&b.cancel,true)}
    kai_watch_backup_said(w,.Running,"")
}

@(private="file")
kai_backup_run :: proc(b:^Kai_Backup) {
    defer vcs.thread_end()
    team:remote.Team
    e:=remote.team_open(&team,b.s)
    if e==.None {
        _,e=ka.backup(b.s,&team,b.link,b.revision,&b.progress,&b.cancel)
    }
    if e!=.None {
        b.failed=true
        b.why_length=copy(b.why[:],team.why!=""?team.why:vcs.error_text(e))
    }
    if team.store!=nil {remote.team_close(&team)}
    sync.atomic_store(&b.ended,true)
    sync.sema_post(b.wake)
}

@(private="file")
kai_watch_backup_said :: proc(w:^Kai_Watch,state:Kai_Backup_State,why:string) {
    sync.mutex_lock(&w.lock)
    changed:=w.backup_state!=state
    w.backup_state=state
    w.backup_why_length=copy(w.backup_why[:],why)
    sync.mutex_unlock(&w.lock)
    if changed {sync.atomic_add(&w.moved,1)}
}

// What the server of the open project's org was told this machine holds.
@(private="file")
Kai_Held :: struct {
    on:^vcs.Conn,          // the watching connection it was told on
    revision:vcs.Revision, // zero: nothing
}

// Tells the server of target's org, on the watching session, whether this
// machine holds the files of target's main whole, when that changed since it
// was told, the watching session is another, or again asks: a meeting took
// the port the server knew.
@(private="file")
kai_watch_hold :: proc(team:^remote.Team,target:remote.Link,watching:^remote.Session,peers:^remote.Peers,told:^Kai_Held,again:bool) {
    if watching.c==nil || target.repo=={} {
        told^={}
        return
    }
    main,published:=remote.team_bookmark(team,target.org,target.repo,ka.BOOKMARK_DEFAULT)
    same:=told.on==watching.c && !again
    if same && main==told.revision {return}
    holds:vcs.Revision
    if published {
        if lacking,e:=remote.files_lacking(team.store,main,nil);e==.None && len(lacking)==0 {holds=main}
    }
    if same && holds==told.revision {return}
    if remote.peers_hold(peers,watching,target.org,target.repo,holds)==.None {told^={watching.c,holds}}
}

// Reads every org of the machine and the refs of its repositories from its
// server, on a session of its own, after the watching session of target's org
// is set: what moves after the read comes as an event. True when a server did
// not answer.
@(private="file")
kai_watch_sync :: proc(w:^Kai_Watch,team:^remote.Team,target:remote.Link,watching:^remote.Session) -> (failed:bool) {
    servers:[KAI_ORGS]Kai_Server
    count:=0
    for id in remote.team_org_ids(team) {
        if count==KAI_ORGS {break}
        _,server,e:=remote.team_org(team,id)
        if e!=.None {continue}
        x:=&servers[count]
        count+=1
        x^={org=id,state=.Offline}
        x.host_length=copy(x.host[:],remote.server_host(server))
        if held,ok:=kai_watch_server(w,id);ok {x.answered=held.answered}
        team.why=""
        if id==target.org && watching.c==nil {
            if remote.team_connect(team,id,watching,&w.stop)==.None && remote.watch(watching,id)!=.None {remote.session_close(watching)}
        }
        x.watching=id==target.org && watching.c!=nil
        se:remote.Session
        if remote.team_connect(team,id,&se,&w.stop)!=.None {
            x.why_length=copy(x.why[:],team.why)
            failed=true
            if id==target.org {kai_watch_locks_stale(w,target)}
            continue
        }
        defer remote.session_close(&se)
        o,oe:=remote.team_org_refresh(team,&se,id,server)
        if oe==.None {
            for r in o.repos {
                if _,re:=remote.team_refs_sync(team,&se,id,r.id);re!=.None {oe=re}
            }
        }
        if oe==.Unreachable {
            x.why_length=copy(x.why[:],team.why)
            failed=true
            if id==target.org {kai_watch_locks_stale(w,target)}
            continue
        }
        x.state,x.answered=.Connected,time.now()._nsec
        if oe!=.None {x.why_length=copy(x.why[:],team.why)}
        if id==target.org && oe==.None && target.repo!={} {kai_watch_locks_read(w,team,&se,target)}
    }
    sync.mutex_lock(&w.lock)
    w.servers,w.server_count=servers,count
    sync.mutex_unlock(&w.lock)
    return
}

// What an event of the watching session moved, read again on a session of its own.
@(private="file")
kai_watch_event :: proc(w:^Kai_Watch,team:^remote.Team,target:remote.Link,event:^remote.Event) {
    if event.kind==.Note {
        // The note is in the session's buffer until its next call: copied now.
        sync.mutex_lock(&w.lock)
        if w.note_count==KAI_NOTES {
            copy(w.notes[:],w.notes[1:])
            w.note_count-=1
        }
        n:=&w.notes[w.note_count]
        w.note_count+=1
        n.org,n.from=target.org,event.from
        n.length=copy(n.bytes[:],event.note)
        sync.mutex_unlock(&w.lock)
        return
    }
    se:remote.Session
    if remote.team_connect(team,target.org,&se,&w.stop)!=.None {
        kai_watch_offline(w,target.org,team.why)
        return
    }
    defer remote.session_close(&se)
    #partial switch event.kind {
    case .Refs: remote.team_refs_sync(team,&se,target.org,event.repo)
    case .Org:
        if _,server,e:=remote.team_org(team,target.org);e==.None {remote.team_org_refresh(team,&se,target.org,server)}
    case .Locks:
        if event.repo==target.repo {kai_watch_locks_read(w,team,&se,target)}
    }
    sync.mutex_lock(&w.lock)
    for &x in w.servers[:w.server_count] {
        if x.org==target.org {x.state,x.answered,x.why_length=.Connected,time.now()._nsec,0}
    }
    sync.mutex_unlock(&w.lock)
}

@(private="file")
kai_watch_offline :: proc(w:^Kai_Watch,org:vcs.Org_Id,why:string) {
    sync.mutex_lock(&w.lock)
    for &x in w.servers[:w.server_count] {
        if x.org!=org {continue}
        x.state,x.watching=.Offline,false
        x.why_length=copy(x.why[:],why)
    }
    if w.locks_of.org==org {w.locks_stale=true}
    sync.mutex_unlock(&w.lock)
}

@(private="file")
kai_watch_watching :: proc(w:^Kai_Watch,org:vcs.Org_Id,watching:bool) {
    sync.mutex_lock(&w.lock)
    for &x in w.servers[:w.server_count] {
        if x.org==org {x.watching=watching}
    }
    sync.mutex_unlock(&w.lock)
}

@(private="file")
kai_watch_locks_stale :: proc(w:^Kai_Watch,target:remote.Link) {
    sync.mutex_lock(&w.lock)
    if w.locks_of==target {w.locks_stale=true}
    sync.mutex_unlock(&w.lock)
}

// The locks of target's repository, as its server says them now.
@(private="file")
kai_watch_locks_read :: proc(w:^Kai_Watch,team:^remote.Team,se:^remote.Session,target:remote.Link) {
    held,e:=remote.locks_read(se,target.org,target.repo)
    if e!=.None {
        kai_watch_locks_stale(w,target)
        return
    }
    o,_,_:=remote.team_org(team,target.org)
    list:=make([]ka.Lock_View,len(held.locks),context.temp_allocator)
    for x,i in held.locks {list[i]={path=x.path,holder=ka.member_text(&o,x.holder),mine=x.holder==team.identity.key,expires=x.expires}}
    kai_watch_locks_set(w,target,list)
}
