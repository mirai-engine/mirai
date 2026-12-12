package editor

import "base:runtime"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:store"

// What keeps the Kai views fresh without polling: one thread, owned by the
// team (Kai_Team.watch) and stopped with it, with a remote.Team of its own on
// the editor's store. It reads every org of the machine, and the refs of each
// of its repositories, from their servers when it starts and when asked
// (Refresh, a write of the team, a job that ended), and holds one session
// to the org of the open project (with none, the machine's first org) on
// which it watches, reads and holds: a moved ref, lock or member list is
// read again on it as it moves, and what a member sends this device (a note)
// goes to the frames. Who of the open repository's members is online is read
// on it too (remote.presence), again whenever one goes online or offline or
// the org moves, and as it watches again after the server was away. It also tells that server when this machine holds the files
// of the open project's main whole, and serves them to the members the
// server then introduces while they download it (remote.Peers): their
// downloads take from this machine what its link carries and the rest from
// the server. And it backs up the newest commit of the open project on that
// server, on a thread of its own, whenever the server lacks it: after a
// commit, when the server answers again, when a job with the server ended.
// A backup the server refused waits for one of those, since asking again
// changes nothing; one it did not answer is tried again after
// KAI_RETRY_MIN, doubling up to KAI_RETRY_MAX.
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
KAI_SESSIONS :: 16 // live sessions of the open repository a frame lists
KAI_PRESENCE :: 64 // members of the open repository whose presence is kept
KAI_HOST :: 128 // bytes of a server's host:port
KAI_ROOT :: 1024 // bytes of the open project's folder

// Whether the newest commit of the open project is on its org's server.
Kai_Backup_State :: enum u8 {
    None,    // it is, or there is nothing to back up
    Running, // it goes up now
    Waiting, // the server did not take it: it goes up when the server answers
}

// One backup at a time, on a thread of its own. The watch thread writes it
// while none runs, and sets cancel; the frames read progress alone.
Kai_Backup :: struct {
    thread:^thread.Thread,
    s:^store.Store,
    link:remote.Link,
    revision:vcs.Revision,
    cancel:bool,    // atomic
    ended:bool,     // atomic: its thread returned, setting it last
    progress:remote.Progress, // of every backup so far: only added to
    error:vcs.Error,
    why:[2*KAI_TEXT]u8, // as long as a job's: a refusal names paths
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
    members:remote.Peers_Counts, // what this machine served to members since the editor started
    lock:sync.Mutex,    // of what follows
    asked:bool,         // a read of every org, asked by a frame
    target:remote.Link, // the org and repository of the open project; zero: none
    root:[KAI_ROOT]u8,  // the open project's folder
    root_length:int,
    backup_asked:bool,  // a look at whether the newest commit is on the server, asked by a frame
    backup_state:Kai_Backup_State,
    backup_base:i64,    // the bytes of backup.progress before the one that runs
    backup_why:[2*KAI_TEXT]u8,
    backup_why_length:int,
    servers:[KAI_ORGS]Kai_Server,
    server_count:int,
    locks_arena:vmem.Arena,
    locks:[]ka.Lock_View, // of locks_of's repository, in locks_arena
    locks_of:remote.Link,
    locks_stale:bool,     // its server did not answer since: the locks are as it said last
    notes:[KAI_NOTES]Kai_Note,
    note_count:int,
    sessions:[KAI_SESSIONS]remote.Live_Session, // the live sessions of target's repository others host
    session_count:int,
    presence:[KAI_PRESENCE]remote.Presence, // the members of presence_of's repository but this device
    presence_count:int,
    presence_of:remote.Link, // zero: none read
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
    w.presence_count,w.presence_of=0,{}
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
    if busy {sync.sema_post(&w.wake)}
}

// Whether the newest commit of the open project is on its org's server, how
// many bytes of it went up so far and why it waits, in the temp allocator.
kai_watch_backup :: proc(w:^Kai_Watch) -> (state:Kai_Backup_State,bytes:i64,why:string) {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    return w.backup_state,sync.atomic_load(&w.backup.progress.bytes)-w.backup_base,strings.clone(string(w.backup_why[:w.backup_why_length]),context.temp_allocator)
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
    for x,i in w.locks {locks[i]={path=strings.clone(x.path,allocator),holder=strings.clone(x.holder,allocator),mine=x.mine,rule=x.rule}}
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
    for x,i in list {kept[i]={path=strings.clone(x.path,a),holder=strings.clone(x.holder,a),mine=x.mine,rule=x.rule}}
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
    peers:remote.Peers
    remote.peers_init(&peers,w.s,team.identity,&w.members,runtime.heap_allocator())
    defer remote.peers_stop(&peers)
    told:Kai_Held
    b:=&w.backup
    defer if b.thread!=nil {
        sync.atomic_store(&b.cancel,true)
        thread.join(b.thread)
        thread.destroy(b.thread)
        b.thread=nil
    }
    target:remote.Link
    backoff:=KAI_RETRY_MIN
    scheduled,at:=true,time.tick_now() // the next read of every org, when scheduled
    backup_wanted:=false               // a look at whether the server lacks the newest commit, once no backup runs
    backup_backoff:=KAI_RETRY_MIN
    backup_retry,backup_at:=false,time.Tick{} // a backup the server did not answer goes again at backup_at
    for !sync.atomic_load(&w.stop) {
        defer free_all(context.temp_allocator)
        sync.mutex_lock(&w.lock)
        asked,next:=w.asked,w.target
        if w.backup_asked {backup_wanted=true}
        w.asked,w.backup_asked=false,false
        root:=strings.clone(string(w.root[:w.root_length]),context.temp_allocator)
        sync.mutex_unlock(&w.lock)
        if b.thread!=nil && sync.atomic_load(&w.busy) {sync.atomic_store(&b.cancel,true)}
        if b.thread!=nil && sync.atomic_load(&b.ended) {
            thread.join(b.thread)
            thread.destroy(b.thread)
            b.thread=nil
            kai_watch_backup_said(w,b.error!=.None?.Waiting:.None,string(b.why[:b.why_length]))
            if b.error==.Unreachable && !sync.atomic_load(&w.busy) {
                backup_retry,backup_at=true,time.tick_add(time.tick_now(),backup_backoff)
                backup_backoff=min(2*backup_backoff,KAI_RETRY_MAX)
            } else if b.error==.None {
                backup_backoff=KAI_RETRY_MIN
            }
        }
        if backup_retry && time.tick_diff(backup_at,time.tick_now())>=0 {backup_retry,backup_wanted=false,true}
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
            kai_watch_hold(&team,target,&watching,&peers,&told)
            backup_wanted=true
            sync.atomic_add(&w.moved,1)
        }
        if backup_wanted && b.thread==nil {
            backup_wanted=false
            kai_watch_backup_start(w,&team,root)
        }
        if watching.c!=nil {
            event,e:=remote.event_wait(&watching,KAI_WATCH_SLICE)
            if sync.atomic_load(&w.stop) {break}
            switch {
            case e!=.None:
                kai_watch_offline(w,target.org,remote.session_why(&watching,e))
                remote.session_close(&watching)
                scheduled,at=true,time.tick_add(time.tick_now(),backoff)
                backoff=min(2*backoff,KAI_RETRY_MAX)
                sync.atomic_add(&w.moved,1)
            case event.lost:
                // Events came while the session kept as many as it holds: all is read again, and what it holds said again.
                scheduled,at=true,time.tick_now()
                told={}
            case event.kind==.Meet:
                if event.meet.repo==target.repo {remote.peers_meet(&peers,&watching,target.org,event.meet)}
            case event.kind!=.None:
                kai_watch_event(w,&team,target,&watching,&event)
                if event.kind==.Refs {kai_watch_hold(&team,target,&watching,&peers,&told)}
                sync.atomic_add(&w.moved,1)
            }
            continue
        }
        wait:=KAI_RETRY_MAX
        if scheduled {wait=max(time.tick_diff(time.tick_now(),at),0)}
        if backup_retry {wait=min(wait,max(time.tick_diff(time.tick_now(),backup_at),0))}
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
    b.s,b.link,b.revision,b.wake=w.s,l,revision,&w.wake
    b.error,b.why_length=.None,0
    sync.atomic_store(&b.cancel,false)
    sync.atomic_store(&b.ended,false)
    sync.mutex_lock(&w.lock)
    w.backup_base=sync.atomic_load(&b.progress.bytes)
    sync.mutex_unlock(&w.lock)
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    b.thread=thread.create_and_start_with_poly_data(b,kai_backup_run,c)
    if b.thread==nil {
        kai_watch_backup_said(w,.Waiting,"no thread could start: memory ran out")
        return
    }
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
        b.error=e
        b.why_length=kai_text_put(b.why[:],team.why!=""?team.why:vcs.error_text(e))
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
    w.backup_why_length=kai_text_put(w.backup_why[:],why)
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
// was told or the watching session is another.
@(private="file")
kai_watch_hold :: proc(team:^remote.Team,target:remote.Link,watching:^remote.Session,peers:^remote.Peers,told:^Kai_Held) {
    if watching.c==nil || target.repo=={} {
        told^={}
        return
    }
    main,published:=remote.team_bookmark(team,target.org,target.repo,vcs.BOOKMARK_DEFAULT)
    same:=told.on==watching.c
    if same && main==told.revision {return}
    holds:vcs.Revision
    if published {
        if lacking,e:=remote.files_lacking(team.store,main,nil);e==.None && len(lacking)==0 {holds=main}
    }
    if same && holds==told.revision {return}
    if remote.peers_hold(peers,watching,target.org,target.repo,holds)==.None {told^={watching.c,holds}}
}

// Reads every org of the machine and the refs of its repositories from its
// server, the org of target on the watching session, which it opens and
// watches first when it is closed, the others on a session of their own:
// what moves after the read comes as an event. True when a server did not
// answer.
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
        se:remote.Session
        defer remote.session_close(&se)
        l:=&se
        connected:=true
        if id!=target.org || watching.c==nil {
            connected=remote.team_connect(team,id,&se,&w.stop)==.None
            // A session the server lets watch is kept; one it refuses serves this read alone.
            if connected && id==target.org && remote.watch(&se,id)==.None {watching^,se=se,{}}
        }
        if id==target.org && watching.c!=nil {l=watching}
        x.watching=l==watching
        oe:=vcs.Error.Unreachable
        if connected {
            o:authority.Org
            o,oe=remote.team_org_refresh(team,l,id,server)
            if oe==.None {
                for r in o.repos {
                    if _,ee:=remote.team_refs_sync(team,l,id,r.id);ee!=.None {oe=ee}
                }
            }
        }
        if oe==.Unreachable {
            x.why_length=copy(x.why[:],team.why)
            failed=true
            if l==watching {
                remote.session_close(watching)
                x.watching=false
            }
            if id==target.org {
                kai_watch_locks_stale(w,target)
                kai_watch_presence_stale(w,id)
            }
            continue
        }
        x.state,x.answered=.Connected,time.now()._nsec
        if oe!=.None {x.why_length=copy(x.why[:],team.why)}
        if id==target.org && oe==.None && target.repo!={} {
            kai_watch_locks_read(w,team,l,target)
            kai_watch_sessions_read(w,team,l,target)
            kai_watch_presence_read(w,l,target)
        }
    }
    sync.mutex_lock(&w.lock)
    w.servers,w.server_count=servers,count
    sync.mutex_unlock(&w.lock)
    return
}

// What an event of the watching session moved, read again on it.
@(private="file")
kai_watch_event :: proc(w:^Kai_Watch,team:^remote.Team,target:remote.Link,watching:^remote.Session,event:^remote.Event) {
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
    // A request that finds the session ended leaves it to the next wait, which says so.
    #partial switch event.kind {
    case .Refs:
        remote.team_refs_sync(team,watching,target.org,event.repo)
        // A repository's locks move with its refs.
        if event.repo==target.repo {kai_watch_locks_read(w,team,watching,target)}
    case .Org:
        if _,server,e:=remote.team_org(team,target.org);e==.None {remote.team_org_refresh(team,watching,target.org,server)}
        kai_watch_sessions_read(w,team,watching,target)
        kai_watch_presence_read(w,watching,target)
    case .Sessions:
        if event.repo==target.repo {kai_watch_sessions_read(w,team,watching,target)}
    case .Presence:
        kai_watch_presence_read(w,watching,target)
    }
}

// The live sessions of the open project's repository, as the server lists
// them to this device: none when it may see none.
@(private="file")
kai_watch_sessions_read :: proc(w:^Kai_Watch,team:^remote.Team,se:^remote.Session,target:remote.Link) {
    list,_:=remote.live_list(se,target.org,target.repo)
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    w.session_count=0
    for x in list {
        if x.host==team.identity.key || w.session_count==KAI_SESSIONS {continue}
        w.sessions[w.session_count]=x
        w.session_count+=1
    }
}

// Who of the members of target's repository is online, as its server says
// now: none when this device may not ask, each offline when it did not answer.
@(private="file")
kai_watch_presence_read :: proc(w:^Kai_Watch,se:^remote.Session,target:remote.Link) {
    if target.repo=={} {return}
    list,e:=remote.presence(se,target.org,target.repo)
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    if e!=.None && e!=.Unauthorized && w.presence_of==target {
        for &x in w.presence[:w.presence_count] {x.connections=0}
        return
    }
    w.presence_of=target
    w.presence_count=copy(w.presence[:],list)
}

// The members of link's repository but this device and how many connections
// of each watch its org, as the watch read them last; none when it read none.
kai_watch_presence :: proc(w:^Kai_Watch,link:remote.Link,out:[]remote.Presence) -> int {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    if link=={} || w.presence_of!=link {return 0}
    return copy(out,w.presence[:w.presence_count])
}

// The live sessions others host of the open project's repository.
kai_watch_sessions :: proc(w:^Kai_Watch,out:[]remote.Live_Session) -> int {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    return copy(out,w.sessions[:w.session_count])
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
    kai_watch_presence_stale(w,org)
}

// With its server away nobody of org is known online: the members stay, offline, until it answers.
@(private="file")
kai_watch_presence_stale :: proc(w:^Kai_Watch,org:vcs.Org_Id) {
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    if w.presence_of.org!=org {return}
    for &x in w.presence[:w.presence_count] {x.connections=0}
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
    refs,_,e:=remote.refs_read(se,target.org,target.repo)
    if e!=.None {
        kai_watch_locks_stale(w,target)
        return
    }
    o,_,_:=remote.team_org(team,target.org)
    list:=make([dynamic]ka.Lock_View,0,len(refs.holds),context.temp_allocator)
    for &x in refs.holds {
        append(&list,ka.Lock_View{
            path=x.path,
            holder=x.kind==.Rule?ka.rule_text(&o,&x):ka.member_text(&o,x.holders[0]),
            mine=x.kind==.Lock && x.holders[0]==team.identity.key,
            rule=x.kind==.Rule,
        })
    }
    kai_watch_locks_set(w,target,list[:])
}
