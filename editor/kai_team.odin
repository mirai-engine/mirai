package editor

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:std/base"

// The team from the editor: the Kai state of the machine of its store (its
// profile, its orgs and what their servers said last), with a remote.Team on
// the editor's store. The team is the machine's, not the project's (Kai.team):
// a launcher with no project opens it too. Its watch (kai_watch.odin) keeps
// what the views show fresh from the orgs' servers, and its job
// (kai_jobs.odin) moves what a push, a publish or a pull moves. What the views
// show is read into an arena only when the watch says something moved or this
// editor wrote: a frame that changes nothing reads nothing. Every change of an
// org (a member, a repository, an invite, a token) is asked of its server
// while the call waits, and read back.

KAI_TEXT :: 256 // bytes of a text the editor keeps of Kai

// Copies what of text fits in buffer, cut before a character it would split: the bytes copied.
kai_text_put :: proc(buffer:[]u8,text:string) -> int {
    return copy(buffer,text[:base.text_fit(text,len(buffer))])
}

// What the Kai tab shows: the working copy and the log, or the team.
Kai_Tab :: enum u8 {Changes,Team}

// A repository of an org, as the Repositories of the launcher list it.
Kai_Repository :: struct {
    org:int,  // of view.orgs
    repo:int, // of its repos
}

// A row of the team views: a name and what follows it.
Kai_Line :: struct {name,rest:string}

// A member row of an org, preformatted in the team's arena.
Kai_Member_Line :: struct {
    name,rest,key_hex:string,
    role:vcs.Role,
    you:bool,
}

// What the launcher's Team view shows: the org cards, with the card of a new
// org or of a join open, or one org.
Kai_Team_Card :: enum u8 {None,New_Org,Join_Org}
Kai_Team_Cards :: struct {open:Kai_Team_Card}
Kai_Team_Org :: struct {org:vcs.Org_Id}
Kai_Team_Screen :: union #no_nil {Kai_Team_Cards,Kai_Team_Org}

// An invite or a token nobody used yet: what it is, and its id for a drop.
Kai_Pending_Line :: struct {name,rest,hex:string}

// What a view shows of an org, its texts made when it is read.
Kai_Org_Lines :: struct {
    title:string,   // the org's name, in capitals
    role:string,    // "You are admin."
    storage,storage_tone:string,
    summary:string, // "3 members · 1 project" on the launcher card
    server:string,  // "Connected to host:port", "Offline: local work only" or "Connecting to host:port"
    offline:string, // why its server does not answer, as a disabled action says it; "" when it answers
    admins:int,
    members:[]Kai_Member_Line,
    repos:[]Kai_Line,
    invites:[]Kai_Pending_Line,
    tokens:[]Kai_Pending_Line,
}

// What the team views show, in the team's arena.
Kai_Team_View :: struct {
    lines:[]Kai_Org_Lines,  // of orgs
    machine:string,         // "name (device)" of this machine
    default_server:string,  // what a new org's server field starts with (kai.default_server), "" when none
    publish:string,         // the Changes view's line over Publish to main
    orgs:[]ka.Org_View,
    org_names:[]string,     // of orgs, for the publish organization dropdown
    servers:[]Kai_Server,   // of orgs: their server as the watch found it last
    org:int,                // of orgs, the one the open project is in; -1 when none
    link:remote.Link,       // of the open project, when org>=0
    shared:[]ka.Shared_Bookmark,
    locks:[]ka.Lock_View,   // of the open project's repository
    locks_stale:bool,       // its server did not answer since they were read: they may be out of date
    repositories:[]Kai_Repository,
}

// The texts the team views type.
Kai_Fields :: struct {
    name:[vcs.NAME_MAX]u8,
    name_length:int,
    device:[vcs.NAME_MAX]u8,
    device_length:int,
    org:[vcs.NAME_MAX]u8,
    org_length:int,
    invite:[1024]u8,     // to join with
    invite_length:int,
    server:[256]u8,      // a new org's server, host:port#key; starts as kai.default_server
    server_length:int,
    operator:[128]u8,    // the secret of who runs that server, in hex; none on a server open to anyone
    operator_length:int,
    person:[vcs.NAME_MAX]u8, // who the next invite is for; none: whoever has it
    person_length:int,
    role:vcs.Role,       // of the next invite
    public:bool,         // the first publish makes the repository public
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
    team:remote.Team,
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
    secret_org:vcs.Org_Id, // whose it is
    secret_token:bool,     // a token, not an invite
    secret_copied:bool,
    secret_copied_at:time.Tick,
    secret_meta:[160]u8,   // what the line under it says
    secret_meta_length:int,
    publish_org:int,       // of view.orgs, where a first publish goes
    screen:Kai_Team_Screen, // of the launcher's Team view
    profile_open:bool,     // the profile's fields show, to name this machine again
    forget:vcs.Org_Id,     // the org whose Forget asks to be confirmed; none: no question
    scroll:[2]f32,
    width:f32,
    watch:Kai_Watch,
    job:Kai_Job,
    request:Kai_Request,
}

// Opens the team of the editor's store and starts its watch. A team whose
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
    t.team.why=""
    if remote.team_open(&t.team,&s.store)!=.None {
        t.why_length=copy(t.why[:],t.team.why)
        notify(s,fmt.tprintf("Kai: %s",t.team.why))
        return
    }
    t.status,t.why_length=.Open,0
    t.fields.role=.Writer
    t.fields.token_scopes[0],t.fields.token_days=true,1
    if t.team.name=="" {
        host:[128]u8
        name:=os.get_env(ODIN_OS==.Windows?"USERNAME":"USER",context.temp_allocator)
        t.fields.name_length=copy(t.fields.name[:],name)
        device:=vcs.host_name(host[:])
        if cut:=strings.index_byte(device,'.');cut>0 {device=device[:cut]}
        t.fields.device_length=copy(t.fields.device[:],device)
    } else {
        t.fields.name_length=copy(t.fields.name[:],t.team.name)
        t.fields.device_length=copy(t.fields.device[:],t.team.device)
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
    account_task_free(t.account.codes)
    sync.atomic_store(&t.job.cancel,true)
    kai_job_end(&t.job)
    kai_job_clear(&t.job)
    sync.atomic_store(&t.request.cancel,true)
    kai_request_end(&t.request)
    vmem.arena_destroy(&t.request.arena)
    kai_watch_stop(&t.watch)
    if t.status!=.Closed {remote.team_close(&t.team)}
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

// Refresh: every org is read again from its server, and the views follow.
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

// After a write of the team: the watch reads the servers again and the views follow.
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
    vmem.arena_destroy(&t.arena)
    t.view={org=-1}
    if t.status==.Closed || vmem.arena_init_growing(&t.arena)!=nil {return}
    t.moved,t.reread=sync.atomic_load(&t.watch.moved),false
    a:=vmem.arena_allocator(&t.arena)
    v:=&t.view
    ids:=remote.team_org_ids(&t.team)
    orgs:=make([dynamic]ka.Org_View,0,len(ids),a)
    repositories:=make([dynamic]Kai_Repository,a)
    for id in ids {
        o:ka.Org_View
        if ka.org_view(&t.team,id,&o,a)!=.None {continue}
        for _,r in o.repos {append(&repositories,Kai_Repository{len(orgs),r})}
        append(&orgs,o)
    }
    v.orgs,v.repositories=orgs[:],repositories[:]
    v.org_names=make([]string,len(orgs),a)
    v.servers=make([]Kai_Server,len(orgs),a)
    for o,i in orgs {
        v.org_names[i]=o.name
        if server,ok:=kai_watch_server(&t.watch,o.id);ok {v.servers[i]=server} else {v.servers[i]={org=o.id}}
    }
    v.machine=fmt.aprintf("%s (%s)",t.team.name,t.team.device,allocator=a)
    v.default_server=vcs.default_server(a)
    v.lines=make([]Kai_Org_Lines,len(orgs),a)
    for &o,i in orgs {
        x:=&v.lines[i]
        x.title=strings.to_upper(o.name,a)
        x.role=fmt.aprintf("You are %s.",o.role,allocator=a)
        if o.plan.repo_limit>0 {
            used,limit:=i64(o.plan.repo_bytes),i64(o.plan.repo_limit)
            warning:=remote.quota_warning(used,limit)
            x.storage_tone=used>=limit?"danger":warning!=""?"accent":"text_faint"
            x.storage=fmt.aprintf("Storage  %s / %s%s%s",base.bytes_text(used),
                base.bytes_text(limit),warning!=""?"  ·  ":"",warning,allocator=a)
        }
        x.summary=fmt.aprintf("%d %s · %d %s",len(o.members),len(o.members)==1?"member":"members",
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
                name=n.name!=""?fmt.aprintf("For %s",n.name,allocator=a):"For whoever joins",
                rest=fmt.aprintf("%s · %dh left",ka.role_text(n.role),hours,allocator=a),
                hex=ka.hex(n.hash[:8],a),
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
            key:=m.key
            x.members[k]={
                name=fmt.aprintf("%s (%s)",m.name,m.device,allocator=a),
                rest=m.you?fmt.aprintf("%s, this machine",role,allocator=a):role,
                key_hex=ka.hex(key[:8],a),
                role=m.role,
                you=m.you,
            }
        }
        x.repos=make([]Kai_Line,len(o.repos),a)
        for r,k in o.repos {
            what:=fmt.aprintf("%s · %s",kai_access_label(r.access),kai_repo_state(r),allocator=a)
            if bytes,sized:=r.size.?;sized && r.main_state==.Here {what=fmt.aprintf("%s · %s",what,base.bytes_text(bytes),allocator=a)}
            x.repos[k]={r.name,what}
        }
    }
    if len(orgs)>0 {v.publish=fmt.aprintf("Publish this project to %s:",orgs[0].name,allocator=a)}
    // The watch holds a session to the open project's org; with none, to the
    // first org, where what members send this device arrives.
    st:=s.kai.state
    link:remote.Link
    root:=""
    if len(orgs)>0 {link.org=orgs[0].id}
    defer kai_watch_target(&t.watch,link,root)
    if st==nil {return}
    root=st.project.workspace.root
    l,linked:=remote.team_link_of(&t.team,st.project.workspace.repo.id)
    if !linked {return}
    link,v.link=l,l
    for o,i in orgs {
        if o.id!=l.org {continue}
        v.org=i
        for r in o.repos {
            if r.id==l.repo {v.publish=fmt.aprintf("%s in %s, %s",r.name,o.name,kai_access_label(r.access),allocator=a)}
        }
    }
    shared:=make([dynamic]ka.Shared_Bookmark,a)
    ka.repo_bookmarks(&t.team,l.org,l.repo,&shared,a)
    v.shared=shared[:]
    v.locks,v.locks_stale=kai_watch_locks(&t.watch,l,a)
}

// Who a repository is for, as its rows say it.
kai_access_label :: proc(access:authority.Repo_Access) -> string {
    return access==.Org?"org only":ka.access_text(access)
}

// Where a repository's main is, as its rows say it, in the temp allocator.
kai_repo_state :: proc(r:ka.Repo_View) -> string {
    switch r.main_state {
    case .Unpublished: return "not published yet"
    case .Coming: return "main on the server"
    case .Here:
    }
    return "here" if r.linked else "main on the server"
}

// The team to act on, or why there is none; its why is cleared.
kai_team_of :: proc(s:^Session) -> (t:^remote.Team,message:string) {
    if s.kai==nil {return nil,kai_missing(s)}
    kai_team_open(s,retry=true)
    k:=s.kai.team
    if k==nil || k.status==.Closed {
        if k!=nil && k.why_length>0 {return nil,fmt.tprintf("The Kai state of the store is not open: %s",string(k.why[:k.why_length]))}
        return nil,"The Kai state of the store is not open: start the editor with a store this user may write"
    }
    k.team.why=""
    return &k.team,""
}

// The server of the open project's org as the watch found it, and its org's
// view; ok false while the project is in no org.
kai_team_server :: proc(t:^Kai_Team) -> (server:Kai_Server,o:^ka.Org_View,ok:bool) {
    v:=&t.view
    if v.org<0 || v.org>=len(v.orgs) {return}
    return v.servers[v.org],&v.orgs[v.org],true
}

// Who holds the lock of path in the open project's repository, and whether
// it is this device; "" when nobody does.
kai_lock_of :: proc(s:^Session,path:string) -> (holder:string,mine:bool) {
    if s.kai==nil || s.kai.team==nil {return}
    for l in s.kai.team.view.locks {
        if l.path==path {return l.holder,l.mine}
    }
    return
}

// The folder a repository is pulled into: one of the location named after it.
// If an unrelated folder of that name already exists on disk (including
// case-insensitive matches on Windows/macOS), picks <name>-2, <name>-3, ...
kai_clone_folder :: proc(s:^Session,org:vcs.Org_Id,repo:vcs.Repo_Id,name:string) -> string {
    p:=s.projects
    if p==nil {return ""}
    location:=strings.trim_space(string(p.location[:p.location_length]))
    if location=="" || !vcs.repo_name_valid(name) {return ""}
    same_repo :: proc(s:^Session,folder:string,org:vcs.Org_Id,repo:vcs.Repo_Id) -> bool {
        if !ka.project_exists(folder) || s.kai==nil || s.kai.team==nil || s.kai.team.status==.Closed {return false}
        local,_,_,_,ok:=vcs.workspace_working_info(&s.store,folder)
        if !ok {return false}
        l,linked:=remote.team_link_of(&s.kai.team.team,local)
        return linked && l.org==org && l.repo==repo
    }
    candidate:=project.path(location,name,allocator=context.temp_allocator)
    if !os.exists(candidate) || same_repo(s,candidate,org,repo) {return candidate}
    for n in 2..=64 {
        alt:=project.path(location,fmt.tprintf("%s-%d",name,n),allocator=context.temp_allocator)
        if !os.exists(alt) || same_repo(s,alt,org,repo) {return alt}
    }
    return candidate
}
