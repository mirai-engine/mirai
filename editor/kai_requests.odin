package editor

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/remote"
import "mirai:store"
import "mirai:platform"

// What Kai asks a team's server that moves no files: a change of a team and
// of its members, repositories, invites, tokens and locks, a join and a note
// to a member. One at a time in an editor (Kai_Team.request), on a thread of
// its own with a remote.Machine of its own on the editor's store, so no frame
// waits for a server. The frames take what it did between frames
// (kai_request_poll): the views follow, and the editor's own says how it
// failed. One a call of the API asked is kept until that call, which waits on
// its connection, is called again and reads it (api_kai_asked).

Kai_Request_Kind :: enum u8 {
    None,
    Team_New,       // a team of the account on its server, which is its first admin
    Repo_Remove,
    Branch_Remove, // a branch from the team
    Branch_Protect, // a branch of the team stays when main takes it in and nobody removes it, an admin's; or no longer
    Repo_Access,   // who a repository is for, or a member's role in it
    Member_Set,    // a member's role
    Member_Remove,
    Invite,
    Invite_Drop,
    Token,
    Token_Drop,
    Join,          // the team of an invite
    Lock,
    Unlock,
    Protect,          // who changes a path of a repository, an admin's; or its drop
    Note,          // to the editors of a member
}

Kai_Request_State :: enum u8 {
    Idle,
    Running, // its thread runs
    Ended,   // its thread returned, setting it last (atomic): the next poll takes it
    Kept,    // the frames took it: the call that asked it reads how it ended
}

// What is asked: a started request keeps its texts in its arena.
Kai_Request_Params :: struct {
    kind:Kai_Request_Kind,
    team:vcs.Team_Id,
    repo:vcs.Repo_Id,        // Repo_Remove, Branch_Remove, Branch_Protect, Repo_Access
    user:vcs.Principal_Id,
    invite:[16]u8,
    access:authority.Visibility, // Repo_Access: who the repository is for
    key:vcs.Key,             // Member_Set, Member_Remove, Note: the member
    role:vcs.Role,           // Member_Set, Invite; Protect: the least role that changes the path
    keys:[]vcs.Key,          // Protect: the members that commit the path
    hash:[32]u8,             // Invite_Drop, Token_Drop: which
    scopes:authority.Scopes, // Token
    seconds:u32,             // Invite, Token: how long it holds
    server:string,           // Join: host:port#key
    handle:string,           // Join: of the account it makes, for a device with none
    text:string,             // Team_New: its name; Invite: who it is for; Token: its label; Join: the invite; Protect: its path; Branch_Remove, Branch_Protect: its name
    paths:[]string,          // Lock, Unlock
    flag:bool,               // Lock, Unlock, Branch_Remove: force; Protect: ends it; Branch_Protect: on
    edited:bool,             // automatic lock or release
    note:[]u8,               // Note
    offer:u64,               // Note: the invitation it offers, kept once delivered; 0: none
    copy:bool,               // Invite: it goes to the clipboard, as Make invite does
}

Kai_Request :: struct {
    repo:vcs.Repo_Id,
    asked:Kai_Request_Params,
    state:Kai_Request_State, // atomic while its thread runs, which alone writes Ended
    thread:^thread.Thread,
    s:^store.Store,
    local_repo:vcs.Repo_Id,  // Lock, Unlock: snapshotted on the main thread so the worker never reads or mutates the open workspace
    working:vcs.Revision,    // Lock: snapshotted on the main thread
    ticket:u64,              // of the call that waits for it (Call.kept); 0: the editor's own
    cancel:bool,             // atomic: every wait of its thread ends, as Kai closes
    arena:vmem.Arena,        // its texts and the locks it read
    // What it did, which its thread writes before Ended.
    error:vcs.Error,
    why:[2*KAI_TEXT]u8,
    why_length:int,
    team:vcs.Team_Id,          // its team: the one made or joined
    secret:[1024]u8,         // the invite or token made
    secret_length:int,
    released:int,            // Unlock
    said:string,             // Branch_Remove, in arena
    results:[]vcs.Error, // one result per requested lock
    locks:[]ka.Lock_View,    // Lock, Unlock: those of the repository after it, when locks_read
    locks_read:bool,
    made:bool,               // Join: with a new account, which has no recovery code yet
}

// Whether a request runs, or ended for a call that waits for it still.
kai_request_busy :: proc(s:^Session) -> bool {
    if s.kai==nil || s.kai.team==nil {return false}
    q:=&s.kai.team.request
    switch sync.atomic_load(&q.state) {
    case .Idle:
    case .Running,.Ended: return true
    case .Kept:
        if st:=api_state(s);st!=nil {return api.kept_waits(&st.server,q.ticket)}
    }
    return false
}

// Starts a request of the open Kai state: "" or why it does not. ticket: of the
// call that waits for it; 0 for the editor's own.
kai_request_start :: proc(s:^Session,params:Kai_Request_Params,ticket:u64) -> string {
    if s.kai==nil {return kai_missing(s)}
    kai_team_open(s,retry=true)
    t:=s.kai.team
    if t==nil || t.status==.Closed {return "The Kai state of the store is not open: start the editor with a store this user may write"}
    if kai_request_busy(s) {return "Kai asks the team's server something already: wait for its answer"}
    local_repo:vcs.Repo_Id
    working:vcs.Revision
    #partial switch params.kind {
    case .None: return "No request"
    case .Lock,.Unlock:
        w:=kai_workspace(s)
        if w==nil {return kai_missing(s)}
        local_repo=w.repo.id
        working=vcs.repo_working(&w.repo)
    }
    q:=&t.request
    kai_request_end(q)
    vmem.arena_destroy(&q.arena)
    q^={asked=params,state=.Running,s=&s.store,local_repo=local_repo,working=working,ticket=ticket,team=params.team}
    failed:=vmem.arena_init_growing(&q.arena)!=nil
    a:=vmem.arena_allocator(&q.arena)
    x:=&q.asked
    e:runtime.Allocator_Error
    if !failed {x.server,e=strings.clone(params.server,a);failed=e!=nil}
    if !failed {x.handle,e=strings.clone(params.handle,a);failed=e!=nil}
    if !failed {x.text,e=strings.clone(params.text,a);failed=e!=nil}
    if !failed {x.note,e=slice.clone(params.note,a);failed=e!=nil}
    if !failed {x.keys,e=slice.clone(params.keys,a);failed=e!=nil}
    if !failed {x.paths,e=make([]string,len(params.paths),a);failed=e!=nil}
    for path,i in params.paths {
        if !failed {x.paths[i],e=strings.clone(path,a);failed=e!=nil}
    }
    if !failed {
        c:=runtime.default_context()
        c.allocator,c.logger=runtime.heap_allocator(),context.logger
        q.thread=thread.create_and_start_with_poly_data(q,kai_request_run,c)
        failed=q.thread==nil
    }
    if failed {
        vmem.arena_destroy(&q.arena)
        q^={}
        return "Kai could not ask the team's server: memory ran out"
    }
    return ""
}

// Waits for the request's thread, which ends once its server answered or did not within its time.
kai_request_end :: proc(q:^Kai_Request) {
    if q.thread==nil {return}
    thread.join(q.thread)
    thread.destroy(q.thread)
    q.thread=nil
}

// The request's thread: a remote.Machine of its own on the store, which it closes.
@(private="file")
kai_request_run :: proc(q:^Kai_Request) {
    defer vcs.thread_end()
    machine:remote.Machine
    e:=remote.machine_open(&machine,q.s)
    opened:=e==.None
    machine.cancel=&q.cancel
    if opened {e=kai_request_work(q,&machine)}
    if e!=.None {q.why_length=copy(q.why[:],machine.why!=""?machine.why:vcs.error_text(e))}
    if opened {remote.machine_close(&machine)}
    q.error=e
    sync.atomic_store(&q.state,.Ended)
}

@(private="file")
kai_request_work :: proc(q:^Kai_Request,t:^remote.Machine) -> vcs.Error {
    a:=&q.asked
    switch a.kind {
    case .None:
    case .Team_New:
        if t.user_id=={} {t.why="sign this device in first, in Projects > Account or with "+vcs.PROGRAM+" login";return .Unauthorized}
        q.team=remote.machine_team_create(t,a.text,a.text) or_return
    case .Repo_Access:
        if a.text!="" {
            if a.flag {return client.repo_member_remove(t,a.repo,a.text)}
            return client.repo_member_set(t,a.repo,a.text,a.role)
        }
        if a.user=={} {return client.repo_visibility_set(t,a.repo,a.access)}
        if a.flag {return remote.machine_repo_member_remove(t,a.repo,a.user)}
        return remote.machine_repo_member_set(t,a.repo,{a.user,a.role})
    case .Repo_Remove: return remote.machine_repo_delete(t,a.repo)
    case .Branch_Remove:
        said:=ka.team_branch_remove(q.s,t,{server=t.server,repo=a.repo},a.text,a.flag,&q.cancel) or_return
        q.said,_=strings.clone(said,vmem.arena_allocator(&q.arena))
    case .Branch_Protect: return ka.team_branch_protect(t,{server=t.server,repo=a.repo},a.text,a.flag,&q.cancel)
    case .Protect: return ka.path_protect(t,a.repo,a.text,a.role,a.keys,a.flag,&q.cancel)
    case .Member_Set: return remote.machine_team_member_set(t,a.team,{a.user,a.role})
    case .Member_Remove: return remote.machine_team_member_remove(t,a.team,a.user)
    case .Invite:
        scope:=client.team_scope(a.team)
        if a.repo!={} {scope=client.repo_scope(a.repo)}
        text:=remote.machine_invite_make(t,scope,a.role,a.seconds,label=a.text) or_return
        if a.copy && t.server==vcs.OFFICIAL_SERVER {
            text=fmt.tprintf("https://"+vcs.OFFICIAL_HOST+"/invite/%s",text)
        }
        q.secret_length=copy(q.secret[:],text)
    case .Join:
        server:=a.server!=""?a.server:t.server!=""?t.server:vcs.default_server()
        result,made,e:=client.join(t,server,a.text,a.handle,t.name,t.device)
        q.made=made
        if e==.Unauthorized && a.handle=="" && (t.user_id=={} || t.server!=server) {
            t.why="this device has no account there: sign in first, in Projects > Account, or give the username of a new one"
        }
        if e!=.None {return e}
        if result.scope.kind==.Team {q.team=vcs.Team_Id(result.scope.id)}
        else {q.repo=vcs.Repo_Id(result.scope.id)}
    case .Invite_Drop,.Token,.Token_Drop:
        server:=remote.machine_server(t,a.team) or_return
        se:remote.Session
        remote.machine_connect(t,&se) or_return
        defer remote.session_close(&se)
        e:vcs.Error
        #partial switch a.kind {
        case .Invite_Drop: e=remote.invite_drop(&se,client.team_scope(a.team),a.invite)
        case .Token_Drop: e=remote.token_drop(&se,a.team,a.hash)
        case .Token:
            secret:[32]u8
            if secret,e=remote.token_make(&se,a.team,a.scopes,a.text,a.seconds);e==.None {
                q.secret_length=copy(q.secret[:],remote.token_text(server,a.team,secret,remote.TOKEN_MARK))
            }
        }
        if e!=.None {return remote.machine_said(t,&se,e)}
        remote.machine_team_refresh(t,&se,a.team,server)
    case .Lock,.Unlock:
        e:vcs.Error
        if a.kind==.Unlock {
            q.released,e=ka.unlock_repo(q.local_repo,t,a.paths,a.flag,&q.cancel)
        } else {
            q.results=make([]vcs.Error,len(a.paths),vmem.arena_allocator(&q.arena))
            if len(q.results)!=len(a.paths) {return .Out_Of_Memory}
            first:=""
            for path,i in a.paths {
                _,err:=ka.lock_at(q.s,q.local_repo,q.working,t,path,a.flag,&q.cancel)
                q.results[i]=err
                if err==.None {continue}
                if e==.None || e==.Locked {e,first=err,t.why}
                if err==.Unreachable || sync.atomic_load(&q.cancel) {
                    for &left in q.results[i+1:] {left=err}
                    break
                }
            }
            t.why=first
        }
        // Who holds what shows in the views from now on, also after a lock another device holds.
        why:=t.why
        memory:=vmem.arena_allocator(&q.arena)
        list:=make([dynamic]ka.Lock_View,memory)
        if ka.locks_repo(q.local_repo,t,&list,memory,&q.cancel)==.None {q.locks,q.locks_read=list[:],true}
        t.why=why
        return e
    case .Note:
        se:remote.Session
        remote.machine_connect(t,&se) or_return
        defer remote.session_close(&se)
        delivered,e:=remote.note(&se,a.team,a.key,a.note)
        if e!=.None {return remote.machine_said(t,&se,e)}
        if delivered==0 {
            t.why="that member has no editor connected to the team's server now"
            return .Missing
        }
    }
    return .None
}

// Between frames: what a request that ended did goes to the views. The
// editor's own says how it failed; one a call asked is kept for it.
kai_request_poll :: proc(s:^Session) {
    t:=s.kai.team
    q:=&t.request
    if sync.atomic_load(&q.state)!=.Ended {return}
    kai_request_end(q)
    a:=&q.asked
    if st:=s.kai.state;st!=nil && q.locks_read {
        if l,e:=ka.project_of(&st.project,&t.machine);e==.None {kai_watch_locks_set(&t.watch,l,q.locks)}
    }
    if q.error==.None {
        secret:=string(q.secret[:q.secret_length])
        #partial switch a.kind {
        case .Invite:
            titles:=[vcs.Role]string{.None="No-role",.Reader="Reader",.Writer="Writer",.Admin="Admin"}
            title:=titles[a.role]
            kai_secret_offer(t,a.team,secret,false,fmt.tprintf("%s invite%s · one machine, once, within %d hours · shown this once",title,a.text!=""?fmt.tprintf(" for %s",a.text):"",a.seconds/3600))
            if a.copy && kai_invite_copy(s) {notify(s,fmt.tprintf("%s invite copied to clipboard",title))}
        case .Token: kai_secret_offer(t,a.team,secret,true,fmt.tprintf("Token %s · %d days · shown this once",a.text,a.seconds/(24*3600)))
        case .Join:
            if q.ticket==0 {
                t.fields.invite_length=0
                if q.team!={} {kai_team_screen_set(s,Kai_Team_Entry{team=q.team})}
                else {kai_team_screen_set(s,Kai_Team_Cards{})}
            }
        case .Note:
            if a.offer!=0 {collab_invite_sent(s,a.key,a.offer)}
        }
    }
    if s.kai.state!=nil && (a.kind==.Lock || a.kind==.Unlock) {kai_locks_settle(s,q)}
    kai_team_wrote(s)
    if p:=s.projects;p!=nil && p.shown {projects_rows_read(s)}
    if q.ticket!=0 {
        q.state=.Kept
        return
    }
    q.state=.Idle
    if q.made {notify(s,"Your new account has no recovery code. Make one in Kai Web, under Account.")}
    if q.error==.Stale && a.kind==.Lock {
        notify(s,"Newer on main. Update from main before locking this file.")
    } else if q.error!=.None && !(a.edited && q.error==.Locked) {
        notify(s,fmt.tprintf("Kai: %s",string(q.why[:q.why_length])))
    }
    if st:=s.kai.state;st!=nil && kai_workspace(s)!=nil {kai_lock_apart(s,st,st.view.files)}
}

@(private)
kai_locks_settle :: proc(s:^Session,q:^Kai_Request) {
    st,a:=s.kai.state,&q.asked
    if a.kind==.Unlock {
        if q.error!=.None {
            if a.edited {st.retry_at=platform.clock_seconds()+5}
            return
        }
        for path,&m in st.merges {
            if len(a.paths)>0 && !slice.contains(a.paths,path) {continue}
            if _,mine:=kai_lock_of(s,path);len(a.paths)==0 && !mine && m.state!=.Held {continue}
            if m.state!=.Merges {m.state=.Released}
            m.edited,m.release=false,false
        }
        return
    }
    for path,i in a.paths {
        err:=i<len(q.results)?q.results[i]:q.error
        m,ok:=&st.merges[path]
        if !ok || m.state==.Merges {continue}
        #partial switch err {
        case .None: m.state=.Held
        case .Locked:
            m.state=.Blocked
            for lock in q.locks {
                if vcs.path_under(path,lock.path) {notify(s,fmt.tprintf("%s is locked by %s",path,lock.holder))}
            }
            if !q.locks_read {m.state=.Retry}
        case .Stale: m.state=.Stale
        case: m.state=.Retry
        }
        if m.state==.Retry {st.retry_at=platform.clock_seconds()+5}
    }
}
