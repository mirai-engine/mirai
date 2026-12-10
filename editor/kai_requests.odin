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
import "mirai:kai/remote"
import "mirai:store"

// What Kai asks an org's server that moves no files: a change of an org and
// of its members, repositories, invites, tokens and locks, a join and a note
// to a member. One at a time in an editor (Kai_Team.request), on a thread of
// its own with a remote.Team of its own on the editor's store, so no frame
// waits for a server. The frames take what it did between frames
// (kai_request_poll): the views follow, and the editor's own says how it
// failed. One a call of the API asked is kept until that call, which waits on
// its connection, is called again and reads it (api_kai_asked).

Kai_Request_Kind :: enum u8 {
    None,
    Org_New,       // an org on a server, this device its first admin
    Org_Add,       // the open project into an org, as a repository of it
    Repo_Remove,
    Repo_Access,   // who a repository is for, or a member's role in it
    Member_Set,    // a member's role
    Member_Remove,
    Invite,
    Invite_Drop,
    Token,
    Token_Drop,
    Join,          // the org of an invite
    Lock,
    Unlock,
    Rule,          // who changes a path of a repository, an admin's; or its drop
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
    org:vcs.Org_Id,
    repo:vcs.Repo_Id,        // Repo_Remove, Repo_Access
    access:ka.Access_Change, // Repo_Access; Org_Add: who the repository is for
    key:vcs.Key,             // Member_Set, Member_Remove, Note: the member
    role:vcs.Role,           // Member_Set, Invite; Rule: the least role that changes its path
    keys:[]vcs.Key,          // Rule: the members that change its path
    hash:[32]u8,             // Invite_Drop, Token_Drop: which
    scopes:authority.Scopes, // Token
    seconds:u32,             // Invite, Token: how long it holds
    operator:[32]u8,         // Org_New: the secret of who runs the server; zero on one open to anyone
    server:string,           // Org_New: host:port#key
    text:string,             // Org_New: its name; Invite: who it is for; Token: its label; Join: the invite; Rule: its path
    paths:[]string,          // Lock, Unlock
    flag:bool,               // Lock, Unlock: force; Rule: drops it
    note:[]u8,               // Note
    offer:u64,               // Note: the invitation it offers, kept once delivered; 0: none
    copy:bool,               // Invite: it goes to the clipboard, as Make invite does
}

Kai_Request :: struct {
    asked:Kai_Request_Params,
    state:Kai_Request_State, // atomic while its thread runs, which alone writes Ended
    thread:^thread.Thread,
    s:^store.Store,
    local_repo:vcs.Repo_Id,  // Org_Add, Lock, Unlock: snapshotted on the main thread so the worker never reads or mutates the open workspace
    working:vcs.Revision,    // Lock: snapshotted on the main thread
    root:string,             // Org_Add: snapshotted in arena on the main thread
    ticket:u64,              // of the call that waits for it (Call.kept); 0: the editor's own
    cancel:bool,             // atomic: every wait of its thread ends, as the team closes
    arena:vmem.Arena,        // its texts and the locks it read
    // What it did, which its thread writes before Ended.
    error:vcs.Error,
    why:[2*KAI_TEXT]u8,
    why_length:int,
    org:vcs.Org_Id,          // its org: the one made or joined
    secret:[1024]u8,         // the invite or token made
    secret_length:int,
    released:int,            // Unlock
    locks:[]ka.Lock_View,    // Lock, Unlock: those of the repository after it, when locks_read
    locks_read:bool,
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

// Starts a request of the open team: "" or why it does not. ticket: of the
// call that waits for it; 0 for the editor's own.
kai_request_start :: proc(s:^Session,params:Kai_Request_Params,ticket:u64) -> string {
    if s.kai==nil {return kai_missing(s)}
    kai_team_open(s,retry=true)
    t:=s.kai.team
    if t==nil || t.status==.Closed {return "The Kai state of the store is not open: start the editor with a store this user may write"}
    if kai_request_busy(s) {return "Kai asks the org's server something already: wait for its answer"}
    local_repo:vcs.Repo_Id
    working:vcs.Revision
    root:string
    #partial switch params.kind {
    case .None: return "No request"
    case .Org_Add,.Lock,.Unlock:
        if s.kai.state==nil {return kai_missing(s)}
        w:=&s.kai.state.project.workspace
        local_repo=w.repo.id
        working=vcs.repo_working(&w.repo)
        root=w.root
    }
    q:=&t.request
    kai_request_end(q)
    vmem.arena_destroy(&q.arena)
    q^={asked=params,state=.Running,s=&s.store,local_repo=local_repo,working=working,ticket=ticket,org=params.org}
    failed:=vmem.arena_init_growing(&q.arena)!=nil
    a:=vmem.arena_allocator(&q.arena)
    x:=&q.asked
    e:runtime.Allocator_Error
    if !failed {q.root,e=strings.clone(root,a);failed=e!=nil}
    if !failed {x.server,e=strings.clone(params.server,a);failed=e!=nil}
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
        return "Kai could not ask the org's server: memory ran out"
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

// The request's thread: a team of its own on the store, which it closes.
@(private="file")
kai_request_run :: proc(q:^Kai_Request) {
    defer vcs.thread_end()
    team:remote.Team
    e:=remote.team_open(&team,q.s)
    opened:=e==.None
    team.cancel=&q.cancel
    if opened {e=kai_request_work(q,&team)}
    if e!=.None {q.why_length=copy(q.why[:],team.why!=""?team.why:vcs.error_text(e))}
    if opened {remote.team_close(&team)}
    q.error=e
    sync.atomic_store(&q.state,.Ended)
}

@(private="file")
kai_request_work :: proc(q:^Kai_Request,t:^remote.Team) -> vcs.Error {
    a:=&q.asked
    switch a.kind {
    case .None:
    case .Org_New: q.org=remote.team_org_create(t,a.server,a.text,a.operator) or_return
    case .Org_Add:
        _,e:=ka.project_join_repo(q.local_repo,q.root,t,a.org,a.access.access.? or_else .Org)
        return e
    case .Repo_Access: return ka.repo_access_set(t,a.org,a.repo,a.access,&q.cancel)
    case .Repo_Remove: return remote.team_repo_remove(t,a.org,a.repo)
    case .Rule: return ka.rule_set(t,a.org,a.repo,a.text,a.role,a.keys,a.flag,&q.cancel)
    case .Member_Set:
        o,_:=remote.team_org(t,a.org) or_return
        for m in o.members {
            if m.key!=a.key {continue}
            member:=m
            member.role=a.role
            return remote.team_member_set(t,a.org,member)
        }
        return .Missing
    case .Member_Remove: return remote.team_member_remove(t,a.org,a.key)
    case .Invite:
        text:=remote.team_invite(t,a.org,a.role,a.text,a.seconds) or_return
        q.secret_length=copy(q.secret[:],text)
    case .Join: q.org=remote.team_join(t,a.text) or_return
    case .Invite_Drop,.Token,.Token_Drop:
        _,server:=remote.team_org(t,a.org) or_return
        se:remote.Session
        remote.team_connect(t,a.org,&se) or_return
        defer remote.session_close(&se)
        e:vcs.Error
        #partial switch a.kind {
        case .Invite_Drop: e=remote.invite_drop(&se,a.org,a.hash)
        case .Token_Drop: e=remote.token_drop(&se,a.org,a.hash)
        case .Token:
            secret:[32]u8
            if secret,e=remote.token_make(&se,a.org,a.scopes,a.text,a.seconds);e==.None {
                q.secret_length=copy(q.secret[:],remote.invite_text(server,a.org,secret,remote.TOKEN_MARK))
            }
        }
        if e!=.None {return remote.team_said(t,&se,e)}
        remote.team_org_refresh(t,&se,a.org,server)
    case .Lock,.Unlock:
        e:vcs.Error
        if a.kind==.Unlock {
            q.released,e=ka.unlock_repo(q.local_repo,t,a.paths,a.flag)
        } else {
            for path in a.paths {
                if _,e=ka.lock_at(q.s,q.local_repo,q.working,t,path,a.flag);e!=.None {break}
            }
        }
        // Who holds what shows in the views from now on, also after a lock another device holds.
        why:=t.why
        memory:=vmem.arena_allocator(&q.arena)
        list:=make([dynamic]ka.Lock_View,memory)
        if ka.locks_repo(q.local_repo,t,&list,memory)==.None {q.locks,q.locks_read=list[:],true}
        t.why=why
        return e
    case .Note:
        se:remote.Session
        remote.team_connect(t,a.org,&se) or_return
        defer remote.session_close(&se)
        delivered,e:=remote.note(&se,a.org,a.key,a.note)
        if e!=.None {return remote.team_said(t,&se,e)}
        if delivered==0 {
            t.why="that member has no editor connected to the org's server now"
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
        if l,e:=ka.project_of(&st.project,&t.team);e==.None {kai_watch_locks_set(&t.watch,l,q.locks)}
    }
    if q.error==.None {
        secret:=string(q.secret[:q.secret_length])
        #partial switch a.kind {
        case .Invite:
            titles:=[vcs.Role]string{.None="No-role",.Reader="Reader",.Writer="Writer",.Admin="Admin"}
            title:=titles[a.role]
            kai_secret_offer(t,a.org,secret,false,fmt.tprintf("%s invite%s · one machine, once, within %d hours · shown this once",title,a.text!=""?fmt.tprintf(" for %s",a.text):"",a.seconds/3600))
            if a.copy && kai_invite_copy(s) {notify(s,fmt.tprintf("%s invite copied to clipboard",title))}
        case .Token: kai_secret_offer(t,a.org,secret,true,fmt.tprintf("Token %s · %d days · shown this once",a.text,a.seconds/(24*3600)))
        case .Join:
            if q.ticket==0 {
                t.fields.invite_length=0
                kai_team_screen_set(s,Kai_Team_Org{org=q.org})
            }
        case .Note:
            if a.offer!=0 {collab_invite_sent(s,a.key,a.offer)}
        }
    }
    kai_team_wrote(s)
    if p:=s.projects;p!=nil && p.shown {projects_rows_read(s)}
    if q.ticket!=0 {
        q.state=.Kept
        return
    }
    q.state=.Idle
    if q.error!=.None {notify(s,fmt.tprintf("Kai: %s",string(q.why[:q.why_length])))}
}
