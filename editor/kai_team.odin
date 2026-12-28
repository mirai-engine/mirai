package editor

import "base:runtime"
import "core:crypto"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:asset"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:std/base"

// The teams from the editor: the Kai state of the machine of its store (its
// profile, its teams and what their servers said last), with a remote.Machine on
// the editor's store. They are the machine's, not the project's (Kai.team):
// a launcher with no project opens it too. Its watch (kai_watch.odin) keeps
// what the views show fresh from the teams' servers, and its job
// (kai_jobs.odin) moves what a push or a pull moves. What the views
// show is read into an arena only when the watch says something moved or this
// editor wrote: a frame that changes nothing reads nothing. Every change of a
// team (a member, a repository, an invite, a token) is asked of its server
// while the call waits, and read back.

KAI_TEXT :: 256 // bytes of a text the editor keeps of Kai

// Copies what of text fits in buffer, cut before a character it would split: the bytes copied.
kai_text_put :: proc(buffer:[]u8,text:string) -> int {
    return copy(buffer,text[:base.text_fit(text,len(buffer))])
}

// Views of the project repository.
Kai_Tab :: enum u8 {Changes,History,Access}

// Launcher projects include personal repositories and direct invitations.
Kai_Repository :: struct {
    owner:string,
    repo:ka.Repo_View,
    offline:bool,
}

// A row of the team views: a name and what follows it.
Kai_Line :: struct {name,rest:string}

// A member row of a team, preformatted in the arena of Kai_Team.
Kai_Member_Line :: struct {
    name,rest,key_hex:string,
    role:vcs.Role,
    you:bool,
}

// What the launcher's Team view shows: the team cards, with the card of a new
// team or of a join open, or one team.
Kai_Team_Card :: enum u8 {None,New_Team,Join_Team}
Kai_Team_Cards :: struct {open:Kai_Team_Card}
Kai_Team_Entry :: struct {
    team:vcs.Team_Id,
    tab:enum {Projects,Members,Tokens},
    inviting:bool,
    scroll:[2]f32,
}
Kai_Team_Screen :: union #no_nil {Kai_Team_Cards,Kai_Team_Entry}

// An invite or a token nobody used yet: what it is, and its id for a drop.
Kai_Pending_Line :: struct {name,rest,hex:string}

// What a view shows of a team, its texts made when it is read.
Kai_Team_Lines :: struct {
    title:string,   // the team's name, in capitals
    role:string,    // "You are admin."
    storage,storage_tone:string,
    summary,role_line:string,
    server:string,  // "Connected to host:port", "Offline: local work only" or "Connecting to host:port"
    offline:string, // why its server does not answer, as a disabled action says it; "" when it answers
    admins:int,
    members:[]Kai_Member_Line,
    repos:[]Kai_Line,
    invites:[]Kai_Pending_Line,
    tokens:[]Kai_Pending_Line,
}

// What the team views show, in the arena of Kai_Team.
Kai_Team_View :: struct {
    lines:[]Kai_Team_Lines,  // of teams
    default_server:string,  // kai.default_server, "" when none
    owner,repository:string,
    server:Kai_Server,
    visibility:authority.Visibility,
    collaborators:[]Kai_Member_Line,
    handles:map[vcs.Key]string, // signing device to account
    owners:map[string]string, // lock holder (name@device) to account
    teams:[]ka.Team_View,
    team_names:[]string,     // of teams, for the push team dropdown
    servers:[]Kai_Server,   // of teams: their server as the watch found it last
    team:int,                // of teams, the one the open project is in; -1 when none
    role:vcs.Role,
    link:remote.Link,       // of the open project, including a personal project
    shared:[]ka.Shared_Branch,
    locks:[]ka.Lock_View,   // of the open project's repository
    asset_locks:map[string]bool, // registry path to whether it is ours
    locks_stale:bool,       // its server did not answer since they were read: they may be out of date
    repositories:[]Kai_Repository,
}

// The texts the team views type.
Kai_Fields :: struct {
    name:[vcs.NAME_MAX]u8,
    name_length:int,
    device:[vcs.NAME_MAX]u8,
    device_length:int,
    team:[vcs.NAME_MAX]u8,
    team_length:int,
    handle:[vcs.NAME_MAX+2]u8,
    handle_length:int,
    invite:[1024]u8,     // to join with
    invite_length:int,
    server:[256]u8,      // of the account, host:port#key; starts as that of the login, or kai.default_server
    server_length:int,
    operator:[128]u8,    // to create an account on a closed server: the secret of who runs it, in hex
    operator_length:int,
    role:vcs.Role,       // of the next invite
    public:bool,         // the first push makes the repository public
    token_label:[vcs.NAME_MAX]u8, // what the next token is for
    token_label_length:int,
    token_scopes:[KAI_SCOPES]bool, // of the next token, by KAI_SCOPE_NAMES
    token_days:int,      // of KAI_TOKEN_DAYS, how long the next token holds
}

// The scopes a token gives, as kai.token names them, and how long one holds.
KAI_SCOPES :: 3
KAI_SCOPE_NAMES :: [KAI_SCOPES]string{"read","cache-read","cache-write"}
KAI_TOKEN_DAYS :: [4]int{7,30,90,365}

// Whether the machine's Kai state opened.
Kai_Team_Status :: enum u8 {
    Closed, // the Kai state of the store does not open (why): an action tries again
    Open,
}

Kai_Team :: struct {
    account:Account_View,
    recovery:Recovery_Code,
    machine:remote.Machine,
    status:Kai_Team_Status,
    why:[KAI_TEXT]u8,      // why the state does not open
    why_length:int,
    moved:u64,             // of the watch when the view was read
    reread:bool,           // written during a frame: the view is read again between frames
    arena:vmem.Arena,
    view:Kai_Team_View,
    fields:Kai_Fields,
    secret:[1024]u8,       // the invite or token made last: shown once, to copy
    secret_length:int,
    secret_team:vcs.Team_Id, // whose it is
    secret_token:bool,     // a token, not an invite
    secret_copied:bool,
    secret_copied_at:time.Tick,
    secret_meta:[160]u8,   // what the line under it says
    secret_meta_length:int,
    push_team:int,       // of view.teams, where a first push goes
    screen:Kai_Team_Screen, // of the launcher's Team view
    scroll:[2]f32,
    width:f32,
    watch:Kai_Watch,
    job:Kai_Job,
    request:Kai_Request,
}

// Opens the teams of the editor's store and starts their watch. A machine whose
// state did not open opens again only when retry: what an action of the
// person asks, never a frame.
kai_team_open :: proc(s:^Session,retry:=false) {
    k:=s.kai
    if k==nil {return}
    t:=k.team
    if t!=nil && (t.status!=.Closed || !retry) {return}
    if t==nil {
        e:runtime.Allocator_Error
        if t,e=new(Kai_Team);e!=nil {return}
        k.team=t
        // Guest catalog requests use the account worker even without a machine identity.
        t.fields.server_length=copy(t.fields.server[:],vcs.default_server())
    }
    if s.store.root=="" {
        if s.store_error==.Unsupported_Layout {
            t.why_length=copy(t.why[:],
                "Incompatible store version. Keep the old folder and start Mirai with --store <new folder>.")
        } else if s.store_error!=.None {
            t.why_length=copy(t.why[:],fmt.tprintf("Cannot open the store (%v).",s.store_error))
        }
        return
    }
    t.machine.why=""
    if remote.machine_open(&t.machine,&s.store)!=.None {
        t.why_length=copy(t.why[:],ka.said(t.machine.why))
        notify(s,fmt.tprintf("Kai: %s",ka.said(t.machine.why)))
        return
    }
    t.status,t.why_length=.Open,0
    if t.machine.server!="" {t.fields.server_length=copy(t.fields.server[:],t.machine.server)}
    t.fields.role=.Writer
    t.fields.token_scopes[0],t.fields.token_days=true,1
    if t.machine.name=="" {
        host:[128]u8
        name:=os.get_env(ODIN_OS==.Windows?"USERNAME":"USER",context.temp_allocator)
        t.fields.name_length=copy(t.fields.name[:],name)
        device:=vcs.host_name(host[:])
        if cut:=strings.index_byte(device,'.');cut>0 {device=device[:cut]}
        t.fields.device_length=copy(t.fields.device[:],device)
    } else {
        t.fields.name_length=copy(t.fields.name[:],t.machine.name)
        t.fields.device_length=copy(t.fields.device[:],t.machine.device)
    }
    kai_watch_start(&t.watch,&s.store)
    kai_team_read(s)
}

kai_team_close :: proc(s:^Session) {
    k:=s.kai
    if k==nil || k.team==nil {return}
    t:=k.team
    account_task_free(t.account.catalog)
    account_task_free(t.account.match)
    account_task_free(t.account.task)
    account_task_free(t.account.view)
    account_task_free(t.account.reply)
    account_pair_free(t.account.pairing)
    crypto.zero_explicit(&t.recovery,size_of(t.recovery))
    sync.atomic_store(&t.job.cancel,true)
    kai_job_end(&t.job)
    kai_job_clear(&t.job)
    sync.atomic_store(&t.request.cancel,true)
    kai_request_end(&t.request)
    vmem.arena_destroy(&t.request.arena)
    kai_watch_stop(&t.watch)
    if t.status!=.Closed {remote.machine_close(&t.machine)}
    vmem.arena_destroy(&t.arena)
    free(t)
    k.team=nil
}

// Between frames: a job or a request that ended, what the watch read since
// and the notes members sent this device.
kai_team_poll :: proc(s:^Session) {
    if s.kai==nil {return}
    t:=s.kai.team
    if t==nil {return}
    account_poll(s,t)
    if t.status==.Closed {return}
    kai_job_poll(s)
    kai_request_poll(s)
    moved:=sync.atomic_load(&t.watch.moved)
    if moved==t.moved && !t.reread {return}
    kai_team_read(s)
    kai_read(s)
    if p:=s.projects;p!=nil && p.shown {projects_rows_read(s)}
}

// Refresh: every team is read again from its server, and the views follow.
kai_team_refresh :: proc(s:^Session) {
    if s.kai!=nil {
        kai_team_open(s,retry=true)
        if t:=s.kai.team;t!=nil && t.status!=.Closed {
            t.account.refresh=true
            kai_watch_ask(&t.watch)
            kai_team_read(s)
        }
        kai_read(s)
    }
    if p:=s.projects;p!=nil && p.shown {projects_rows_read(s)}
}

// After a write to a team: the watch reads the servers again and the views follow.
kai_team_wrote :: proc(s:^Session) {
    t:=s.kai.team
    if t==nil || t.status==.Closed {return}
    kai_watch_ask(&t.watch)
    kai_team_read(s)
    kai_read(s)
}

// What the team views show, read again into the arena.
kai_team_read :: proc(s:^Session) {
    t:=s.kai.team
    if t==nil {return}
    editor_ui_wake(s)
    was_offline:=t.view.server.state==.Offline
    vmem.arena_destroy(&t.arena)
    t.view={team=-1}
    if t.status==.Closed || vmem.arena_init_growing(&t.arena)!=nil {return}
    t.moved,t.reread=sync.atomic_load(&t.watch.moved),false
    a:=vmem.arena_allocator(&t.arena)
    v:=&t.view
    kai_machine_reload(&t.machine)
    ids:=remote.machine_team_ids(&t.machine)
    teams:=make([dynamic]ka.Team_View,0,len(ids),a)
    repositories:=make([dynamic]Kai_Repository,a)
    for id in ids {
        o:ka.Team_View
        if ka.team_view(&t.machine,id,&o,a)!=.None {continue}
        append(&teams,o)
    }
    v.teams=teams[:]
    v.team_names=make([]string,len(teams)+1,a)
    v.team_names[0]="Personal"
    if t.machine.handle!="" {v.team_names[0]=fmt.aprintf("Personal (@%s)",t.machine.handle,allocator=a)}
    v.servers=make([]Kai_Server,len(teams),a)
    for o,i in teams {
        v.team_names[i+1]=o.name
        if server,ok:=kai_watch_server(&t.watch,o.id);ok {v.servers[i]=server} else {v.servers[i]={team=o.id}}
    }
    links:=remote.machine_links(&t.machine)
    server,_:=kai_watch_server(&t.watch,{})
    for rid in remote.machine_repo_ids(&t.machine) {
        r,e:=remote.machine_repo(&t.machine,rid)
        if e!=.None {continue}
        listed:=false
        for o in teams {if r.owner==authority.team_owner(o.id) {listed=true;break}}
        if listed {continue}
        owner:=kai_owner(&t.machine,&r,a)
        x,err:=client.repo_view(&t.machine,&r,links,a)
        if err!=.None {continue}
        append(&repositories,Kai_Repository{owner,x,server.state==.Offline})
    }
    for o,i in teams {
        for r in o.repos {append(&repositories,Kai_Repository{o.name,r,v.servers[i].state==.Offline})}
    }
    v.repositories=repositories[:]
    v.default_server=vcs.default_server(a)
    v.lines=make([]Kai_Team_Lines,len(teams),a)
    for &o,i in teams {
        x:=&v.lines[i]
        x.title=strings.to_upper(o.name,a)
        x.role=fmt.aprintf("You are %s.",o.role,allocator=a)
        if o.usage.repo_limit>0 {
            used,limit:=i64(o.usage.repo_bytes),i64(o.usage.repo_limit)
            warning:=remote.quota_warning(used,limit)
            x.storage_tone=used>=limit?"danger":warning!=""?"accent":"text_faint"
            x.storage=fmt.aprintf("Storage  %s / %s%s%s",base.bytes_text(used),
                base.bytes_text(limit),warning!=""?"  ·  ":"",warning,allocator=a)
        }
        role:=o.role=="admin"?"Admin":o.role=="writer"?"Writer":o.role=="reader"?"Reader":"None"
        x.role_line=fmt.aprintf("· %s",role,allocator=a)
        x.summary=fmt.aprintf("%s · %d %s · %d %s",role,
            len(o.members),len(o.members)==1?"member":"members",
            len(o.repos),len(o.repos)==1?"project":"projects",allocator=a)
        server:=&v.servers[i]
        switch server.state {
        case .Unknown: x.server=fmt.aprintf("Connecting to %s",o.server,allocator=a)
        case .Connected: x.server=fmt.aprintf("Connected to %s",o.server,allocator=a)
        case .Offline:
            x.server="Offline: local work only"
            if server.why_length==0 {
                x.offline=fmt.aprintf("The server %s does not answer: commits and pulls of what an earlier one brought go on here",o.server,allocator=a)
            } else {
                why:=transmute([]u8)strings.clone(string(server.why[:server.why_length]),a)
                if 'a'<=why[0] && why[0]<='z' {why[0]-=32}
                x.offline=string(why)
            }
        }
        now:=time.now()._nsec
        x.invites=make([]Kai_Pending_Line,len(o.invites),a)
        for &n,k in o.invites {
            hours:=max(n.expires-now,0)/i64(time.Hour)
            x.invites[k]={
                name=fmt.aprintf("%s invite code",ka.role_text(n.role),allocator=a),
                rest=fmt.aprintf("%dh left",hours,allocator=a),
                hex=ka.hex(n.id[:8],a),
            }
        }
        x.tokens=make([]Kai_Pending_Line,len(o.tokens),a)
        for &n,k in o.tokens {
            words:=make([dynamic]string,0,KAI_SCOPES,context.temp_allocator)
            if .Read in n.scopes {append(&words,"read")}
            if .Cache_Read in n.scopes {append(&words,"cache-read")}
            if .Cache_Write in n.scopes {append(&words,"cache-write")}
            left:="never ends"
            if n.expires>0 {left=fmt.tprintf("%d days left",max(n.expires-now,0)/i64(24*time.Hour))}
            x.tokens[k]={
                name=n.label!=""?n.label:"Unnamed token",
                rest=fmt.aprintf("%s · %s",strings.join(words[:],", ",context.temp_allocator),left,allocator=a),
                hex=ka.hex(n.hash[:8],a),
            }
        }
        x.members=make([]Kai_Member_Line,len(o.members),a)
        for m,k in o.members {
            role:=ka.role_text(m.role)
            if m.role==.Admin {x.admins+=1}
            key:=m.user
            x.members[k]={
                name=fmt.aprintf("%s (%s)",m.name,m.handle,allocator=a),
                rest=m.you?fmt.aprintf("%s, this machine",role,allocator=a):role,
                key_hex=ka.hex(key[:8],a),
                role=m.role,
                you=m.you,
            }
        }
        x.repos=make([]Kai_Line,len(o.repos),a)
        for r,k in o.repos {
            what:=fmt.aprintf("%s · %s",kai_access_label(r.visibility),kai_repo_state(r),allocator=a)
            if bytes,sized:=r.size.?;sized && r.main_state==.Here {what=fmt.aprintf("%s · %s",what,base.bytes_text(bytes),allocator=a)}
            x.repos[k]={r.name,what}
        }
    }
    st:=s.kai.state
    link:remote.Link
    root:=""
    defer kai_watch_target(&t.watch,link,root)
    if st==nil {return}
    root=st.project.workspace.root
    l,linked:=remote.machine_link_of(&t.machine,st.project.workspace.repo.id)
    if !linked || l.server!=t.machine.server {return}
    l.server=t.machine.server
    link,v.link=l,l
    v.role,_=remote.machine_role(&t.machine,l.repo)
    x,_:=remote.machine_repo(&t.machine,l.repo)
    v.owner=kai_owner(&t.machine,&x,a)
    v.server,v.visibility=server,x.visibility
    for o,i in teams {
        if x.owner==authority.team_owner(o.id) {v.team,v.owner,v.server=i,o.name,v.servers[i];break}
    }
    if was_offline && v.server.state==.Connected {kai_lock_retry(st)}
    v.repository=fmt.aprintf("%s/%s",v.owner,x.name,allocator=a)
    members:=make([dynamic]Kai_Member_Line,a)
    v.handles=make(map[vcs.Key]string,allocator=a)
    v.owners=make(map[string]string,allocator=a)
    for m in client.repo_directory(&t.machine,l.repo).members {
        handle:=fmt.aprintf("@%s",m.user.handle,allocator=a)
        for d in m.user.devices {
            v.handles[d.key]=handle
            v.owners[fmt.aprintf("%s@%s",m.user.name,d.name,allocator=a)]=handle
        }
        if x.owner.kind==.User && x.owner!=authority.user_owner(m.user.id) {
            append(&members,Kai_Member_Line{name=handle,role=m.role,rest=ka.role_text(m.role),
                you=m.user.id==t.machine.user_id})
        }
    }
    v.collaborators=members[:]
    shared:=make([dynamic]ka.Shared_Branch,a)
    ka.repo_branches(&t.machine,l.repo,&shared,a)
    v.shared=shared[:]
    v.locks,v.locks_stale=kai_watch_locks(&t.watch,l,a)
    if s.app!=nil && s.app.assets!=nil && len(v.locks)>0 {
        v.asset_locks=make(map[string]bool,allocator=a)
        for lock in v.locks {
            if lock.protected {continue}
            file:=project.path(s.project_root,lock.path,allocator=context.temp_allocator)
            if path,inside:=asset.registry_relative(&s.app.assets.registry,file);inside {
                v.asset_locks[strings.clone(path,a)]=lock.mine
            }
        }
    }
}

kai_owner :: proc(t:^remote.Machine,r:^authority.Repo,a:runtime.Allocator) -> string {
    handle:=client.owner_handle(t,r)
    if handle=="" {return r.owner.kind==.User?"Personal":"Team"}
    if r.owner.kind==.User {return fmt.aprintf("@%s",handle,allocator=a)}
    return strings.clone(handle,a)
}

// Who a repository is for, as its rows say it.
kai_access_label :: proc(access:authority.Visibility) -> string {
    names:=[authority.Visibility]string{.Private="Private",.Public="Public"}
    return names[access]
}

// Where a repository's main is, as its rows say it, in the temp allocator.
kai_repo_state :: proc(r:ka.Repo_View) -> string {
    switch r.main_state {
    case .Unpushed: return "not pushed yet"
    case .Coming: return "main on the server"
    case .Here:
    }
    return "here" if r.linked else "main on the server"
}

// The team to act on, or why there is none; its why is cleared.
kai_team_of :: proc(s:^Session) -> (t:^remote.Machine,message:string) {
    if s.kai==nil {return nil,kai_missing(s)}
    kai_team_open(s,retry=true)
    k:=s.kai.team
    if k==nil || k.status==.Closed {
        if k!=nil && k.why_length>0 {return nil,fmt.tprintf("The Kai state of the store is not open: %s",string(k.why[:k.why_length]))}
        return nil,"The Kai state of the store is not open: start the editor with a store this user may write"
    }
    k.machine.why=""
    return &k.machine,""
}

// The server of the open project's team as the watch found it, and its team's
// view; ok false while the project is in no team.
kai_team_server :: proc(t:^Kai_Team) -> (server:Kai_Server,o:^ka.Team_View,ok:bool) {
    v:=&t.view
    if v.team<0 || v.team>=len(v.teams) {return}
    return v.servers[v.team],&v.teams[v.team],true
}

// What this device may do in the open project's repository.
kai_role :: proc(t:^Kai_Team) -> vcs.Role {
    return t.view.role
}

kai_repo_team :: proc(t:^remote.Machine,repo:vcs.Repo_Id) -> vcs.Team_Id {
    x,e:=remote.machine_repo(t,repo)
    if e!=.None || x.owner.kind!=.Team {return {}}
    return vcs.Team_Id(x.owner.id)
}

// Requests and transfers can complete a login on a worker with its own machine.
kai_machine_reload :: proc(t:^remote.Machine) {
    next:remote.Machine
    if remote.machine_open(&next,t.store,t.allocator)==.None {
        remote.machine_close(t)
        t^=next
    }
}

// The name kai.switch goes onto a shared branch by: its own, or <name>@remote
// while a local branch has the same name.
kai_shared_name :: proc(s:^Session,b:^ka.Shared_Branch,buffer:[]u8) -> string {
    if b.by!={} || s.kai.state==nil {return b.name}
    for own in s.kai.state.view.branches {
        if own.name==b.name {return fmt.bprintf(buffer,"%s%s",b.name,ka.REMOTE_SUFFIX)}
    }
    return b.name
}

// Who holds the lock of path in the open project's repository, and whether
// it is this device; "" when nobody does.
kai_lock_of :: proc(s:^Session,path:string) -> (holder:string,mine:bool) {
    if s.kai==nil || s.kai.team==nil {return}
    for l in s.kai.team.view.locks {
        if l.path==path || !l.mine && vcs.path_under(path,l.path) {return l.holder,l.mine}
    }
    return
}

// The folder a repository is pulled into: one of the location named after it.
// If an unrelated folder of that name already exists on disk (including
// case-insensitive matches on Windows/macOS), picks <name>-2, <name>-3, ...
kai_clone_folder :: proc(s:^Session,repo:vcs.Repo_Id,name:string) -> string {
    p:=s.projects
    if p==nil {return ""}
    location:=strings.trim_space(string(p.location[:p.location_length]))
    if location=="" || !vcs.repo_name_valid(name) {return ""}
    same_repo :: proc(s:^Session,folder:string,repo:vcs.Repo_Id) -> bool {
        if !ka.project_exists(folder) || s.kai==nil || s.kai.team==nil || s.kai.team.status==.Closed {return false}
        local,_,_,_,ok:=vcs.workspace_working_info(&s.store,folder)
        if !ok {return false}
        l,linked:=remote.machine_link_of(&s.kai.team.machine,local)
        return linked && l.server==s.kai.team.machine.server && l.repo==repo
    }
    candidate:=project.path(location,name,allocator=context.temp_allocator)
    if !os.exists(candidate) || same_repo(s,candidate,repo) {return candidate}
    for n in 2..=64 {
        alt:=project.path(location,fmt.tprintf("%s-%d",name,n),allocator=context.temp_allocator)
        if !os.exists(alt) || same_repo(s,alt,repo) {return alt}
    }
    return candidate
}
