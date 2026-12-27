package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/remote"

// The kai.* methods of the team: this machine's names and its teams on their
// servers (members, repositories, invites and tokens), joining one, the jobs
// that move changes with the server (push, pull) and the locks of
// the project's files, through the procedures
// of cook/kai and kai/remote that `mirai kai` runs. A change of a team is
// asked of its server while the call waits and given back whole; a job runs
// on a thread of its own and its method says how it started, then kai.job
// how far it is. A failure says what failed and how to fix it.

Api_Kai_Member :: struct {
    id,name,handle,role:string,
    you:bool `mirai:"label=This machine"`,
}
Api_Kai_Repository :: struct {
    id,name:string,
    access:string `mirai:"label=Private or public visibility"`,
    role:string `mirai:"label=This machine's role in it: none, reader, writer or admin"`,
    roles:[]Api_Kai_Member `mirai:"optional,label=The members it lists with a role of their own, whatever theirs in the team: an admin's view"`,
    main:string `mirai:"label=The commit main names, once its history is on this machine"`,
    main_state:string `mirai:"label=unpushed, on_server (pushed; its history comes with a pull) or here"`,
    bytes:i64 `mirai:"optional,label=Total file bytes of main's tree when known"`,
    linked:bool `mirai:"label=A workspace of this machine is one of it"`,
}
Api_Kai_Pending :: struct {
    id:string `mirai:"label=The first hex digits of its hash: what remove takes"`,
    name:string `mirai:"label=Who an invite is for, or what a token is for; empty when its maker did not say"`,
    role:string `mirai:"optional,label=Of an invite"`,
    scopes:[]string `mirai:"optional,label=Of a token: read, cache-read, cache-write"`,
    expires_seconds:i64 `mirai:"label=Seconds from now until it ends; 0 never"`,
}
Api_Kai_Server :: struct {
    state:string `mirai:"label=unknown (not asked since the editor started), connected or offline"`,
    host:string `mirai:"label=host:port of the server"`,
    answered_seconds:f64 `mirai:"optional,label=Seconds since it last answered; absent when it did not since the editor started"`,
    why:string `mirai:"optional,label=Why it is offline, or what it refused"`,
}
Api_Kai_Team :: struct {
    id,name,role:string,
    server:Api_Kai_Server,
    members:[]Api_Kai_Member,
    repositories:[]Api_Kai_Repository,
    invites:[]Api_Kai_Pending `mirai:"label=An admin's view: the invites nobody used yet"`,
    tokens:[]Api_Kai_Pending `mirai:"label=An admin's view"`,
}
Api_Kai_Teams :: struct {
    name:string `mirai:"label=Of this machine's person; empty until kai.team names it"`,
    device:string,
    default_server:string `mirai:"label=The server kai.team new uses when it names none (MIRAI_KAI_SERVER or the official server)"`,
    teams:[]Api_Kai_Team,
}
Api_Kai_Login_Params :: struct {
    server:string `mirai:"optional,label=Kai server host:port#key, defaults to the current or configured server"`,
    handle:string `mirai:"optional,label=User handle for first login"`,
    operator:string `mirai:"optional,label=Operator secret for registration on a closed server"`,
}
Api_Kai_Team_Params :: struct {
    name:string `mirai:"optional,label=With device: names this machine's person, which every team it makes or joins shows"`,
    device:string `mirai:"optional,label=With name: this machine's name, as Mac or Studio PC"`,
    new:string `mirai:"optional,label=Makes a team with this handle on server, with this machine its admin"`,
    server:string `mirai:"optional,label=With new: the server, host:port#key as mirai kai serve prints it; none: default_server"`,
    operator:string `mirai:"optional,label=With new: the secret of who runs the server, in hex; none on a server open to anyone"`,
    team:string `mirai:"optional,label=The team, by its name or a prefix of its id; alone: lists only it"`,
}
Api_Kai_Member_Params :: struct {
    team:string `mirai:"label=The team, by its name or a prefix of its id"`,
    member:string `mirai:"label=A member, by handle or user id prefix"`,
    role:string `mirai:"optional,label=Sets the member's role in the team: reader, writer or admin"`,
    remove:bool `mirai:"optional,label=Removes the member from the team"`,
}
Api_Kai_Repo_Params :: struct {
    team:string `mirai:"optional,label=Limit lookup to this team"`,
    repository:string `mirai:"label=Repository name or unique id prefix"`,
    access:string `mirai:"optional,label=With repository: who it is for from now on, private or public"`,
    least:string `mirai:"optional,label=With protect: the least role that changes the path; none: nobody by role"`,
    protect:string `mirai:"optional,label=With repository: a path of it to protect, an admin's: only who least and members say changes it, through every push; with remove: it is protected no more"`,
    members:[]string `mirai:"optional,label=With protect: the members, by handle or user id prefix, that commit the path"`,
    member:string `mirai:"optional,label=With repository: a member's role there, whatever its role in the team"`,
    role:string `mirai:"optional,label=With member: reader, writer or admin"`,
    remove:bool `mirai:"optional,label=With repository alone: removes it from the team; with member: the member is in the repository what the team makes it; with protect: the path is protected no more"`,
}
Api_Kai_Invite_Params :: struct {
    team:string `mirai:"label=The team, by its name or a prefix of its id; alone: lists its invites"`,
    role:string `mirai:"optional,label=Makes an invite of this role: reader, writer or admin"`,
    person:string `mirai:"optional,label=Display name in the team. Leave empty to use the joining member’s name."`,
    hours:int `mirai:"optional,min=1,max=720,label=With role: how long it holds; none: 72"`,
    remove:string `mirai:"optional,label=Removes the invite of this id, as the list gives it"`,
}
Api_Kai_Invite :: struct {
    invite:string `mirai:"label=What one machine joins with, once (kai.join): shown this once"`,
    invites:[]Api_Kai_Pending,
}
Api_Kai_Token_Params :: struct {
    team:string `mirai:"label=The team, by its name or a prefix of its id; alone: lists its tokens"`,
    scopes:[]string `mirai:"optional,label=Makes a token of these: read, cache-read, cache-write"`,
    label:string `mirai:"optional,label=With scopes: what it is for"`,
    days:int `mirai:"optional,min=1,max=366,label=With scopes: how long it holds; none: 30"`,
    remove:string `mirai:"optional,label=Removes the token of this id, as the list gives it"`,
}
Api_Kai_Token :: struct {
    token:string `mirai:"label=What its bearer gives the server: shown this once"`,
    tokens:[]Api_Kai_Pending,
}
Api_Kai_Join_Params :: struct {
    server:string `mirai:"optional,label=Server of the invite code. Defaults to the current server."`,
    invite:string `mirai:"label=The invite's text, as kai.invite gave it"`,
}
Api_Kai_Joined :: struct {
    repository:string,
    team:string,
    name:string,
}
Api_Kai_Job :: struct {
    kind:string `mirai:"label=none, push, pull, clone, switch, merge, revert, restore, branch open, branch close or branch remove"`,
    state:string `mirai:"label=none, running, done, failed or cancelled"`,
    reason:string `mirai:"optional,label=Of a failure: stale (someone pushed meanwhile: kai.push with retry), offline, unauthorized, conflicts, locked or other"`,
    why:string `mirai:"optional,label=Of a failure: what failed and how to fix it"`,
    said:string `mirai:"optional,label=What it did"`,
    commit:string `mirai:"optional,label=The commit it pushed or pulled, or the working copy it stood on"`,
    folder:string `mirai:"optional,label=Of a clone into a new folder, or of the launcher's push and pull"`,
    chunks:i64 `mirai:"label=Chunks moved"`,
    bytes:i64 `mirai:"label=Of them, as files hold them"`,
    total:i64 `mirai:"label=Chunks to move in all, as known so far; 0 while unknown"`,
    bytes_per_second:f64,
    eta_seconds:f64 `mirai:"label=Seconds left, from the chunks left; 0 while unknown"`,
    seconds:f64 `mirai:"label=Since it began to move"`,
    source:string `mirai:"optional,label=What it moves with: server host:port"`,
    conflicts:int `mirai:"optional,label=Of a pull, a switch or a merge: files in conflict"`,
    offline:bool `mirai:"optional,label=Of a pull: the server did not answer, and it took what the last pull brought"`,
}
Api_Kai_Push_Params :: struct {
    description:string `mirai:"optional,label=Describes the commit it makes of your changes"`,
    team:string `mirai:"optional,label=First push owner, defaults to your personal account"`,
    access:string `mirai:"optional,label=First push visibility, private by default or public"`,
    retry:bool `mirai:"optional,label=Pulls the branch first: what a push refused as stale does"`,
}
Api_Kai_Clone_Params :: struct {
    team:string `mirai:"optional,label=Limit lookup to this team"`,
    repository:string `mirai:"label=Repository name or unique id prefix"`,
    folder:string `mirai:"optional,label=Where it goes: empty, not there yet, or a workspace a clone of it left; none: the projects screen's location"`,
}
Api_Kai_Pull_Params :: struct {
    target:string `mirai:"optional,label=What the working copy takes: a shared branch or another machine's commit (person@device, as kai.branch lists it); none: the team's branch of the one the workspace is on, main when it shares none"`,
}
Api_Kai_Lock :: struct {
    path:string,
    holder:string `mirai:"label=person@device, as the team names that machine; of a protected path, who may change it"`,
    mine:bool,
    protected:bool `mirai:"optional,label=A protected path: an admin says who changes it, and no push ends that"`,
}
Api_Kai_Locks :: struct {
    locks:[]Api_Kai_Lock,
    stale:bool `mirai:"label=The server did not answer since they were read: they may be out of date"`,
    released:int `mirai:"optional,label=Of a release: locks it released"`,
}
Api_Kai_Lock_Params :: struct {
    files:[]string `mirai:"optional,label=Project paths of the files it locks, as kai.status lists them; none, and no release: only lists the locks"`,
    release:bool `mirai:"optional,label=Releases the locks of files instead; with no files, every lock this device holds in the repository"`,
    force:bool `mirai:"optional,label=An admin's: takes the locks over from who holds them, or with release drops them whoever holds them"`,
}

@(private)
kai_team_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="kai.login",summary="Signs this device in to Kai for personal and team projects.",params=type_info_of(Api_Kai_Login_Params),result=type_info_of(Api_Kai_Teams),run=api_kai_login})
    api_register(s,st,{name="kai.team",summary="This machine's names and its teams as their servers said last, with each server's status, members, repositories, invites and tokens; names the person and the machine, makes a team on a server, first when asked.",params=type_info_of(Api_Kai_Team_Params),result=type_info_of(Api_Kai_Teams),run=api_kai_team})
    api_register(s,st,{name="kai.member",summary="Sets a member's role in a team or removes the member from it, giving the team back as it is then. An admin's.",params=type_info_of(Api_Kai_Member_Params),result=type_info_of(Api_Kai_Teams),run=api_kai_member})
    api_register(s,st,{name="kai.repo",summary="Changes visibility, repository membership or path protection, or removes a repository.",params=type_info_of(Api_Kai_Repo_Params),result=type_info_of(Api_Kai_Teams),run=api_kai_repo})
    api_register(s,st,{name="kai.invite",summary="The invites of a team nobody used yet; makes one of a role for one machine, once, shown this once, or removes one, first when asked. An admin's.",params=type_info_of(Api_Kai_Invite_Params),result=type_info_of(Api_Kai_Invite),run=api_kai_invite})
    api_register(s,st,{name="kai.token",summary="The tokens of a team: what a build machine or a tool gives its server with no device key; makes one with its scopes, shown this once, or removes one, first when asked. An admin's.",params=type_info_of(Api_Kai_Token_Params),result=type_info_of(Api_Kai_Token),run=api_kai_token})
    api_register(s,st,{name="kai.join",summary="Redeems a project or team invitation on its server.",params=type_info_of(Api_Kai_Join_Params),result=type_info_of(Api_Kai_Joined),run=api_kai_join})
    api_register(s,st,{name="kai.push",summary="Commits and pushes the current branch. First push creates a private personal project unless team or access is specified. Use retry to pull before pushing. Track progress with kai.job.",params=type_info_of(Api_Kai_Push_Params),result=type_info_of(Api_Kai_Job),run=api_kai_push})
    api_register(s,st,{name="kai.clone",summary="Downloads the main branch into a new workspace. Track progress with kai.job.",params=type_info_of(Api_Kai_Clone_Params),result=type_info_of(Api_Kai_Job),run=api_kai_clone})
    api_register(s,st,{name="kai.pull",summary="Starts bringing the team's branch of the one the workspace is on (main when it shares none), or target, from the server and taking it into the working copy: local edits and commits stay, and a file both sides changed is a conflict. With the server away it takes what the last pull brought, and says so. kai.job says how far it is.",params=type_info_of(Api_Kai_Pull_Params),result=type_info_of(Api_Kai_Job),run=api_kai_pull})
    api_register(s,st,{name="kai.job",summary="The job with the server that runs or ended last: what it is, chunks and bytes moved, its speed and time left, its server, and what it did or why it failed.",result=type_info_of(Api_Kai_Job),flags={.Read_Only},run=api_kai_job})
    api_register(s,st,{name="kai.cancel",summary="Stops the job that runs, keeping what it moved for the next one, or dismisses one that ended.",result=type_info_of(Api_Kai_Job),run=api_kai_cancel})
    api_register(s,st,{name="kai.lock",summary="The locks and the protected paths of the project in its team, as its server said last: who holds each. With files it takes their locks on the server first, on the version main has of each: nobody else pushes them until this device pushes them or releases them. With release it releases locks instead.",params=type_info_of(Api_Kai_Lock_Params),result=type_info_of(Api_Kai_Locks),run=api_kai_lock})
}

@(private)
api_kai_machine :: proc(s:^Session,call:^api.Call) -> ^remote.Machine {
    t,message:=kai_team_of(s)
    if t==nil {api.call_fail(call,api.SERVER_ERROR,message)}
    return t
}

// Fails the call with what the team says failed.
@(private)
api_kai_why :: proc(call:^api.Call,t:^remote.Machine,e:vcs.Error) {
    why:=t.why!=""?t.why:vcs.error_text(e)
    api.call_fail(call,e==.Invalid_Argument?api.INVALID_PARAMS:api.SERVER_ERROR,why)
}

// The team text names (ka.team_find); the call fails otherwise.
@(private)
api_kai_team_find :: proc(call:^api.Call,t:^remote.Machine,text:string) -> (team:vcs.Team_Id,ok:bool) {
    e:vcs.Error
    if team,e=ka.team_find(t,text);e!=.None {api_kai_why(call,t,e)}
    return team,e==.None
}

@(private)
api_kai_server_fill :: proc(t:^Kai_Team,team:vcs.Team_Id,host:string,call:^api.Call) -> (r:Api_Kai_Server) {
    STATES :: [Kai_Server_State]string{.Unknown="unknown",.Connected="connected",.Offline="offline"}
    states:=STATES
    r.host=strings.clone(host,call.allocator)
    server,ok:=kai_watch_server(&t.watch,team)
    if !ok {
        r.state="unknown"
        return
    }
    r.state=states[server.state]
    if server.answered>0 {r.answered_seconds=time.duration_seconds(time.since(time.Time{server.answered}))}
    r.why=strings.clone(string(server.why[:server.why_length]),call.allocator)
    return
}

@(private)
api_kai_pending_invites :: proc(list:[]authority.Invite,call:^api.Call) -> []Api_Kai_Pending {
    out:=make([]Api_Kai_Pending,len(list),call.allocator)
    now:=time.now()._nsec
    for &x,i in list {out[i]={id=ka.hex(x.id[:4],call.allocator),name=x.label,role=ka.role_text(x.role),expires_seconds=max(x.expires-now,0)/i64(time.Second)}}
    return out
}

@(private)
api_kai_pending_tokens :: proc(list:[]ka.Token_View,call:^api.Call) -> []Api_Kai_Pending {
    out:=make([]Api_Kai_Pending,len(list),call.allocator)
    now:=time.now()._nsec
    for &x,i in list {
        out[i]={id=ka.hex(x.hash[:4],call.allocator),name=x.label}
        if x.expires>0 {out[i].expires_seconds=max(x.expires-now,1)/i64(time.Second)}
        out[i].scopes=ka.scopes_words(x.scopes,call.allocator)
    }
    return out
}

@(private)
api_kai_teams_fill :: proc(s:^Session,call:^api.Call,t:^remote.Machine,only:vcs.Team_Id={}) {
    k:=s.kai.team
    r:=api.call_result(call,Api_Kai_Teams)
    r.name=strings.clone(t.name,call.allocator)
    r.device=strings.clone(t.device,call.allocator)
    r.default_server=vcs.default_server(call.allocator)
    ids:=remote.machine_team_ids(t)
    teams:=make([dynamic]Api_Kai_Team,0,len(ids),call.allocator)
    MAIN_STATES :: [ka.Repo_Main_State]string{.Unpushed="unpushed",.Coming="on_server",.Here="here"}
    main_states:=MAIN_STATES
    for id in ids {
        if only!={} && id!=only {continue}
        v:ka.Team_View
        if ka.team_view(t,id,&v,call.allocator)!=.None {continue}
        o:=Api_Kai_Team{id=strings.clone(team_hex(id),call.allocator),name=v.name,role=v.role}
        o.server=api_kai_server_fill(k,id,v.server,call)
        o.members=make([]Api_Kai_Member,len(v.members),call.allocator)
        for m,i in v.members {
            key:=m.user
            o.members[i]={ka.hex(key[:4],call.allocator),m.name,m.handle,ka.role_text(m.role),m.you}
        }
        o.repositories=make([]Api_Kai_Repository,len(v.repos),call.allocator)
        for x,i in v.repos {
            repo:=x.id
            doc,_:=remote.machine_repo(t,repo)
            roles:=make([]Api_Kai_Member,len(doc.members),call.allocator)
            d:=client.repo_directory(t,repo)
            for &grant,k in doc.members {
                roles[k]={id=ka.hex(grant.user[:],call.allocator),role=ka.role_text(grant.role),you=grant.user==t.user_id}
                for m in d.members {
                    if m.user.id!=grant.user {continue}
                    roles[k].name=strings.clone(m.user.name,call.allocator)
                    roles[k].handle=strings.clone(m.user.handle,call.allocator)
                }
            }
            o.repositories[i]={ka.hex(repo[:],call.allocator),x.name,x.visibility==.Public?"public":"private",ka.role_text(x.role),roles,x.main,main_states[x.main_state],x.size.? or_else 0,x.linked}
        }
        o.invites=api_kai_pending_invites(v.invites,call)
        o.tokens=api_kai_pending_tokens(v.tokens,call)
        append(&teams,o)
    }
    r.teams=teams[:]
}

// The request a call asked at an earlier call of it; first: it asked none
// yet. q is that request once it ended well, and nil while it runs (the call
// waits on) or when it failed (the call fails with why).
@(private)
api_kai_asked :: proc(s:^Session,call:^api.Call) -> (q:^Kai_Request,first:bool) {
    if call.kept==0 {return nil,true}
    if s.kai!=nil && s.kai.team!=nil {q=&s.kai.team.request}
    state:=q!=nil?sync.atomic_load(&q.state):.Idle
    if state==.Idle || q.ticket!=call.kept {
        api.call_fail(call,api.SERVER_ERROR,"Kai closed while it asked the server: kai.team says what the team is now")
        return nil,false
    }
    if state!=.Kept {
        call.waits=true
        return nil,false
    }
    q.state=.Idle
    if q.error!=.None {
        api.call_fail(call,q.error==.Invalid_Argument?api.INVALID_PARAMS:api.SERVER_ERROR,string(q.why[:q.why_length]))
        return nil,false
    }
    return q,false
}

// Whether a call off the frames goes on, or fails: in a batch nothing waits.
@(private)
api_kai_waits :: proc(call:^api.Call) -> bool {
    if !call.can_wait {api.call_failf(call,api.INVALID_REQUEST,"%s asks the server and waits for its answer: send it in a request of its own, not in a batch",call.method.name)}
    return call.can_wait
}

// Asks the server off the frames (kai_requests.odin). A call of the API
// waits for it on its connection and is called again once it ended, when
// api_kai_asked gives it; a gesture of the person returns, and the views say
// how it ended.
@(private)
api_kai_ask :: proc(s:^Session,call:^api.Call,params:Kai_Request_Params) {
    st:=api_state(s)
    person:=st!=nil && st.person
    ticket:u64
    if !person {
        if !api_kai_waits(call) {return}
        // Another request runs: this one is asked when the call is called again.
        if kai_request_busy(s) {
            call.waits=true
            return
        }
        call.server.ticket+=1
        ticket=call.server.ticket
    }
    if why:=kai_request_start(s,params,ticket);why!="" {
        api.call_fail(call,api.SERVER_ERROR,why)
        return
    }
    call.kept,call.waits=ticket,!person
}

@(private)
api_kai_login :: proc(s:^Session,call:^api.Call) {
    t:=api_kai_machine(s,call)
    if t==nil {return}
    if q,first:=api_kai_asked(s,call);!first {
        if q!=nil {api_kai_teams_fill(s,call,t)}
        return
    }
    p:=api.call_params(call,Api_Kai_Login_Params)
    operator:[32]u8
    if text:=strings.trim_space(p.operator);text!="" && (len(text)!=64 || !vcs.hex_parse(text,operator[:])) {
        api.call_fail(call,api.INVALID_PARAMS,"operator must contain 64 hex digits")
        return
    }
    api_kai_ask(s,call,{kind=.Login,server=strings.trim_space(p.server),text=strings.trim_space(p.handle),operator=operator})
}

@(private)
api_kai_team :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Team_Params)
    t:=api_kai_machine(s,call)
    if t==nil {return}
    if q,first:=api_kai_asked(s,call);!first {
        if q!=nil {api_kai_teams_fill(s,call,t,q.team)}
        return
    }
    names:=p.name!="" || p.device!=""
    verbs:=int(names)+int(p.new!="")
    if verbs>1 {
        api.call_fail(call,api.INVALID_PARAMS,"name with device, and new are given together: give one per call")
        return
    }
    if names {
        if p.team!="" {
            api.call_fail(call,api.INVALID_PARAMS,"name and device name this machine in every team: team does not go with them")
            return
        }
        if e:=remote.machine_profile_set(t,strings.trim_space(p.name),strings.trim_space(p.device));e!=.None {
            api_kai_why(call,t,e)
            return
        }
        kai_team_wrote(s)
        api_kai_teams_fill(s,call,t)
        return
    }
    if p.new=="" && (p.server!="" || p.operator!="") {
        api.call_fail(call,api.INVALID_PARAMS,"server and operator go with new")
        return
    }
    if p.new!="" {
        if p.team!="" {
            api.call_fail(call,api.INVALID_PARAMS,"new makes a team: team names one that is")
            return
        }
        server:=strings.trim_space(p.server)
        if server=="" {server=vcs.default_server()}
        if server=="" {
            api.call_fail(call,api.INVALID_PARAMS,"give server: host:port#key, as mirai kai serve prints it (or set MIRAI_KAI_SERVER)")
            return
        }
        operator:[32]u8
        if text:=strings.trim_space(p.operator);text!="" && (len(text)!=64 || !vcs.hex_parse(text,operator[:])) {
            api.call_fail(call,api.INVALID_PARAMS,"operator is the 64 hex digits mirai kai serve printed as the operator secret")
            return
        }
        api_kai_ask(s,call,{kind=.Team_New,server=server,text=strings.trim_space(p.new),operator=operator})
        return
    }
    if p.team=="" {
        api_kai_teams_fill(s,call,t)
        return
    }
    team,ok:=api_kai_team_find(call,t,p.team)
    if !ok {return}
    api_kai_teams_fill(s,call,t,team)
}

@(private)
api_kai_member :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Member_Params)
    t:=api_kai_machine(s,call)
    if t==nil {return}
    if q,first:=api_kai_asked(s,call);!first {
        if q!=nil {api_kai_teams_fill(s,call,t,q.team)}
        return
    }
    team,ok:=api_kai_team_find(call,t,p.team)
    if !ok {return}
    role,known:=ka.role_of(p.role)
    if (p.role!="" && (!known || role==.None)) || p.remove==known {
        api.call_fail(call,api.INVALID_PARAMS,"give role (reader, writer or admin) or remove, not both")
        return
    }
    m,e:=kai_directory_member(t,client.team_scope(team),p.member)
    if e!=.None {
        api_kai_why(call,t,e)
        return
    }
    if p.remove {
        api_kai_ask(s,call,{kind=.Member_Remove,team=team,user=m.id})
        return
    }
    api_kai_ask(s,call,{kind=.Member_Set,team=team,user=m.id,role=role})
}

@(private)
api_kai_repository :: proc(call:^api.Call,t:^remote.Machine,team,name:string) -> (repo:authority.Repo,ok:bool) {
    if name=="" {
        api.call_fail(call,api.INVALID_PARAMS,"give a repository name or id")
        return
    }
    owner:=""
    if team!="" {
        id,found:=api_kai_team_find(call,t,team)
        if !found {return}
        o,_,_:=remote.machine_team(t,id)
        owner=o.handle
    }
    e:vcs.Error
    if repo,e=ka.repo_find(t,owner,name);e!=.None {api_kai_why(call,t,e);return}
    return repo,true
}

@(private)
api_kai_repo :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Repo_Params)
    t:=api_kai_machine(s,call)
    if t==nil {return}
    if q,first:=api_kai_asked(s,call);!first {
        if q!=nil {api_kai_teams_fill(s,call,t,q.team)}
        return
    }
    repo,ok:=api_kai_repository(call,t,p.team,p.repository)
    if !ok {return}
    team:=kai_repo_team(t,repo.id)
    access,word:=kai_visibility(p.access)
    least,floor:=ka.role_of(p.least)
    role,given:=ka.role_of(p.role)
    if p.protect!="" {
        if p.member!="" || p.access!="" || p.role!="" || (p.least!="" && !floor) || (p.remove && (p.least!="" || len(p.members)>0)) {
            api.call_fail(call,api.INVALID_PARAMS,"protect goes with least and members, or with remove alone")
            return
        }
        paths,valid:=api_kai_paths(call,{p.protect})
        if !valid {return}
        keys:=make([dynamic]vcs.Key,context.temp_allocator)
        for name in p.members {
            m,me:=kai_directory_member(t,client.repo_scope(repo.id),name)
            if me!=.None {
                api_kai_why(call,t,me)
                return
            }
            for d in m.devices {if !d.revoked {append(&keys,d.key)}}
        }
        api_kai_ask(s,call,{kind=.Protect,team=team,repo=repo.id,text=paths[0],role=least,keys=keys[:],flag=p.remove})
        return
    }
    if len(p.members)>0 {
        api.call_fail(call,api.INVALID_PARAMS,"members go with protect")
        return
    }
    switch {
    case p.member!="" && p.access=="" && p.least=="" && given!=p.remove && (p.role=="" || given && role!=.None):
        if strings.has_prefix(p.member,"@") {
            api_kai_ask(s,call,{kind=.Repo_Access,team=team,repo=repo.id,text=p.member,role=role,flag=p.remove})
            return
        }
        m,me:=kai_directory_member(t,client.repo_scope(repo.id),p.member)
        if me!=.None {api_kai_why(call,t,me);return}
        api_kai_ask(s,call,{kind=.Repo_Access,team=team,repo=repo.id,user=m.id,role=role,flag=p.remove})
    case p.member=="" && word && !p.remove && p.least=="" && p.role=="":
        api_kai_ask(s,call,{kind=.Repo_Access,team=team,repo=repo.id,access=access})
    case p.member=="" && p.access=="" && p.least=="" && p.remove:
        api_kai_ask(s,call,{kind=.Repo_Remove,team=team,repo=repo.id})
        return
    case:
        api.call_fail(call,api.INVALID_PARAMS,"repository goes with access (private or public), with protect, with member and role or remove, or with remove alone; kai.clone clones one")
        return
    }
}

@(private)
api_kai_invite :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Invite_Params)
    t:=api_kai_machine(s,call)
    if t==nil {return}
    r:=api.call_result(call,Api_Kai_Invite)
    team:vcs.Team_Id
    if q,first:=api_kai_asked(s,call);!first {
        if q==nil {return}
        team=q.team
        if q.asked.kind==.Invite {r.invite=strings.clone(string(q.secret[:q.secret_length]),call.allocator)}
    } else {
        ok:bool
        if team,ok=api_kai_team_find(call,t,p.team);!ok {return}
        if p.remove!="" && p.role!="" {
            api.call_fail(call,api.INVALID_PARAMS,"role makes an invite and remove removes one: give one per call")
            return
        }
        if p.role=="" && (p.person!="" || p.hours!=0) {
            api.call_fail(call,api.INVALID_PARAMS,"person and hours go with role")
            return
        }
        switch {
        case p.role!="":
            role,known:=ka.role_of(p.role)
            if !known || role==.None {
                api.call_fail(call,api.INVALID_PARAMS,"role is reader, writer or admin")
                return
            }
            params,message:=kai_invite_params(team,role,strings.trim_space(p.person),p.hours)
            if message!="" {
                api.call_fail(call,api.INVALID_PARAMS,message)
                return
            }
            api_kai_ask(s,call,params)
            return
        case p.remove!="":
            o,_,_:=remote.machine_team(t,team)
            id,e:=client.invite_find(t,o.invites[:],p.remove)
            if e!=.None {
                api_kai_why(call,t,e)
                return
            }
            api_kai_ask(s,call,{kind=.Invite_Drop,team=team,invite=id})
            return
        }
    }
    v:ka.Team_View
    if ka.team_view(t,team,&v,call.allocator)==.None {r.invites=api_kai_pending_invites(v.invites,call)}
}

// What Make invite and kai.invite ask: an invite of role to team for person
// (none: whoever joins names itself), good for hours (0: 72); message is why
// it is none. Made, it shows once in the Team view.
kai_invite_params :: proc(team:vcs.Team_Id,role:vcs.Role,person:string,hours:int) -> (params:Kai_Request_Params,message:string) {
    if hours<0 || hours>authority.INVITE_SECONDS_MAX/3600 {return {},fmt.tprintf("an invite holds 1 to %d hours",authority.INVITE_SECONDS_MAX/3600)}
    if person!="" && !vcs.name_valid(person) {return {},"a person's name has 1 to 64 bytes of UTF-8 without control characters"}
    return {kind=.Invite,team=team,role=role,text=person,seconds=hours>0?u32(hours*3600):remote.INVITE_SECONDS},""
}

// Keeps text, an invite or a token just made, for the Team view to show and copy.
@(private)
kai_secret_offer :: proc(k:^Kai_Team,team:vcs.Team_Id,text:string,token:bool,meta:string) {
    k.secret_length=copy(k.secret[:],text)
    k.secret_team,k.secret_token,k.secret_copied=team,token,false
    k.secret_meta_length=copy(k.secret_meta[:],meta)
}

@(private)
api_kai_token :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Token_Params)
    t:=api_kai_machine(s,call)
    if t==nil {return}
    r:=api.call_result(call,Api_Kai_Token)
    team:vcs.Team_Id
    if q,first:=api_kai_asked(s,call);!first {
        if q==nil {return}
        team=q.team
        if q.asked.kind==.Token {r.token=strings.clone(string(q.secret[:q.secret_length]),call.allocator)}
    } else {
        ok:bool
        if team,ok=api_kai_team_find(call,t,p.team);!ok {return}
        if p.remove!="" && len(p.scopes)>0 {
            api.call_fail(call,api.INVALID_PARAMS,"scopes make a token and remove removes one: give one per call")
            return
        }
        if len(p.scopes)==0 && (p.label!="" || p.days!=0) {
            api.call_fail(call,api.INVALID_PARAMS,"label and days go with scopes")
            return
        }
        switch {
        case len(p.scopes)>0:
            scopes,known:=ka.scopes_of(p.scopes)
            if !known {
                api.call_fail(call,api.INVALID_PARAMS,"scopes are read, cache-read and cache-write: give those the token bears")
                return
            }
            label:=strings.trim_space(p.label)
            if len(label)>vcs.NAME_MAX {
                api.call_failf(call,api.INVALID_PARAMS,"a label has at most %d bytes",vcs.NAME_MAX)
                return
            }
            days:=p.days>0?p.days:30
            if days>authority.TOKEN_SECONDS_MAX/(24*3600) {
                api.call_failf(call,api.INVALID_PARAMS,"a token holds 1 to %d days",authority.TOKEN_SECONDS_MAX/(24*3600))
                return
            }
            api_kai_ask(s,call,{kind=.Token,team=team,scopes=scopes,text=label,seconds=u32(days*24*3600)})
            return
        case p.remove!="":
            hash,e:=client.token_find(t,team,p.remove)
            if e!=.None {
                api_kai_why(call,t,e)
                return
            }
            api_kai_ask(s,call,{kind=.Token_Drop,team=team,hash=hash})
            return
        }
    }
    v:ka.Team_View
    if ka.team_view(t,team,&v,call.allocator)==.None {r.tokens=api_kai_pending_tokens(v.tokens,call)}
}

@(private)
api_kai_join :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Join_Params)
    t:=api_kai_machine(s,call)
    if t==nil {return}
    q,first:=api_kai_asked(s,call)
    if first {
        text:=strings.trim_space(p.invite)
        if text=="" {
            api.call_fail(call,api.INVALID_PARAMS,"paste an invite code")
            return
        }
        api_kai_ask(s,call,{kind=.Join,text=text,server=p.server})
        return
    }
    if q==nil {return}
    r:=api.call_result(call,Api_Kai_Joined)
    if q.repo!={} {
        x,_:=remote.machine_repo(t,q.repo)
        r.repository=ka.hex(q.repo[:],call.allocator)
        r.name=strings.clone(x.name,call.allocator)
        return
    }
    o,_,_:=remote.machine_team(t,q.team)
    r.team=strings.clone(team_hex(q.team),call.allocator)
    r.name=strings.clone(o.name,call.allocator)
}

// Fills the result of a job method with the job.
@(private)
api_kai_job_fill :: proc(s:^Session,call:^api.Call) {
    r:=api.call_result(call,Api_Kai_Job)
    r.kind,r.state="none","none"
    if s.kai==nil || s.kai.team==nil {return}
    api_kai_job_of(&s.kai.team.job,r,call)
}

@(private)
api_kai_job_of :: proc(j:^Kai_Job,r:^Api_Kai_Job,call:^api.Call) {
    kinds,states,reasons:=KAI_JOB_KINDS,KAI_JOB_STATES,KAI_JOB_REASONS
    state:=sync.atomic_load(&j.state)
    r.kind,r.state=kinds[j.kind],states[state]
    rate:=kai_job_rate(j)
    r.chunks,r.bytes,r.total=rate.chunks,rate.bytes,rate.total
    r.bytes_per_second,r.eta_seconds,r.seconds=rate.bytes_per_second,rate.eta_seconds,rate.seconds
    if j.kind==.Clone || j.kind==.Push_Folder || j.kind==.Pull_Folder {r.folder=strings.clone(string(j.folder[:j.folder_length]),call.allocator)}
    if j.host_length>0 {r.source=fmt.aprintf("server %s",string(j.host[:j.host_length]),allocator=call.allocator)}
    if kai_job_busy(j) {return}
    // What the thread wrote is read once it ended.
    r.reason=reasons[j.reason]
    if state==.Failed {r.why=strings.clone(string(j.why[:j.why_length]),call.allocator)}
    if state==.Done {r.said=strings.clone(string(j.said[:j.said_length]),call.allocator)}
    r.commit=strings.clone(string(j.commit[:j.commit_length]),call.allocator)
    r.conflicts,r.offline=int(j.conflicts),j.offline
}

// Starts a job for a method and gives it back: false when the call failed.
@(private)
api_kai_job_start :: proc(s:^Session,call:^api.Call,params:Kai_Job_Params) -> bool {
    if message:=kai_job_start(s,params);message!="" {
        api.call_fail(call,api.SERVER_ERROR,message)
        return false
    }
    api_kai_job_fill(s,call)
    return true
}

// The open project's workspace in a team, or the call fails with why not.
@(private)
api_kai_linked :: proc(s:^Session,call:^api.Call) -> (t:^remote.Machine,l:remote.Link,ok:bool) {
    if t=api_kai_machine(s,call);t==nil {return}
    if kai_workspace(s)==nil {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    e:vcs.Error
    if l,e=ka.project_of(&s.kai.state.project,t);e!=.None {
        api_kai_why(call,t,e)
        return
    }
    return t,l,true
}

@(private)
api_kai_clone :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Clone_Params)
    if p.repository=="" {
        api.call_fail(call,api.INVALID_PARAMS,"kai.clone takes a repository, and an optional folder")
        return
    }
    t:=api_kai_machine(s,call)
    if t==nil {return}
    x,ok:=api_kai_repository(call,t,p.team,p.repository)
    if !ok {return}
    folder:=strings.trim_space(p.folder)
    if folder=="" {folder=kai_clone_folder(s,x.id,x.name)}
    if folder=="" {
        api.call_fail(call,api.INVALID_PARAMS,"give folder: where the repository goes (the projects screen has no location)")
        return
    }
    api_kai_job_start(s,call,{kind=.Clone,folder=folder,name=x.name,repo=x.id})
}

@(private)
api_kai_pull :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Pull_Params)
    if _,_,ok:=api_kai_linked(s,call);!ok {return}
    api_kai_job_start(s,call,{kind=.Pull,branch=strings.trim_space(p.target)})
}

// What a push is refused for (a file in conflict, main moved past the
// working copy, a reader's role) the job says: ka.push checks it all
// before it closes the working commit.
@(private)
api_kai_push :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Push_Params)
    t:=api_kai_machine(s,call)
    if t==nil {return}
    if kai_workspace(s)==nil {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    access,known:=kai_visibility(p.access)
    if p.access!="" && !known {
        api.call_fail(call,api.INVALID_PARAMS,"access is private or public")
        return
    }
    // What params a push takes: team with the first one, and never after.
    _,linked:=remote.machine_link_of(t,s.kai.state.project.workspace.repo.id)
    if linked && (p.team!="" || p.access!="") {
        api.call_fail(call,api.INVALID_PARAMS,"the project is already linked: team and access go with its first push; kai.repo changes who it is for")
        return
    }
    params:=Kai_Job_Params{kind=.Push,description=strings.trim_space(p.description),retry=p.retry}
    if p.team!="" {
        ok:bool
        if params.team,ok=api_kai_team_find(call,t,p.team);!ok {return}
    }
    params.access=access
    api_kai_job_start(s,call,params)
}

@(private)
api_kai_job :: proc(s:^Session,call:^api.Call) {api_kai_job_fill(s,call)}

@(private)
api_kai_cancel :: proc(s:^Session,call:^api.Call) {
    kai_job_cancel(s)
    api_kai_job_fill(s,call)
}

@(private)
api_kai_locks_fill :: proc(s:^Session,call:^api.Call,released:=0) {
    r:=api.call_result(call,Api_Kai_Locks)
    r.released=released
    t:=s.kai.team
    if t==nil {return}
    r.stale=t.view.locks_stale
    r.locks=make([]Api_Kai_Lock,len(t.view.locks),call.allocator)
    for x,i in t.view.locks {
        r.locks[i]={strings.clone(x.path,call.allocator),strings.clone(x.holder,call.allocator),x.mine,x.protected}
    }
}

// The paths of files as the project names them, or the call fails.
@(private)
api_kai_paths :: proc(call:^api.Call,files:[]string) -> (paths:[]string,ok:bool) {
    out:=make([dynamic]string,0,len(files),context.temp_allocator)
    for f in files {
        path:=strings.trim_space(f)
        if !vcs.path_valid(path) {
            api.call_failf(call,api.INVALID_PARAMS,"%q is no project path: a path from the project's folder with /, no empty, . or .. part, as kai.status lists it",f)
            return
        }
        append(&out,path)
    }
    return out[:],true
}

@(private)
api_kai_lock :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Lock_Params)
    if q,first:=api_kai_asked(s,call);!first {
        if q!=nil {api_kai_locks_fill(s,call,q.released)}
        return
    }
    if s.kai==nil || s.kai.state==nil {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    if len(p.files)==0 && !p.release {
        if p.force {
            api.call_fail(call,api.INVALID_PARAMS,"force goes with files it locks or with release")
            return
        }
        api_kai_locks_fill(s,call)
        return
    }
    paths,valid:=api_kai_paths(call,p.files)
    if !valid {return}
    if _,_,ok:=api_kai_linked(s,call);!ok {return}
    api_kai_ask(s,call,{kind=p.release?.Unlock:.Lock,paths=paths,flag=p.force})
}

// The names of the shared branches that point at revision, apart by commas, in allocator.
kai_shared_names :: proc(s:^Session,revision:vcs.Revision,allocator:=context.temp_allocator) -> string {
    if s.kai==nil || s.kai.team==nil {return ""}
    names:=make([dynamic]string,context.temp_allocator)
    for &b in s.kai.team.view.shared {
        if b.target==revision {append(&names,kai_shared_name(s,&b,make([]u8,vcs.BRANCH_NAME_MAX+len(ka.REMOTE_SUFFIX),context.temp_allocator)))}
    }
    return strings.join(names[:],", ",allocator)
}

// What kai.branch lists of the project: its shared branches after the
// workspace's own, <name>@remote where one of those has the name.
@(private)
api_kai_shared :: proc(s:^Session,call:^api.Call,out:^[dynamic]Api_Kai_Branch) {
    w:=kai_workspace(s)
    if s.kai.team==nil {return}
    for &b in s.kai.team.view.shared {
        buffer:[vcs.BRANCH_NAME_MAX+len(ka.REMOTE_SUFFIX)]u8
        x:=Api_Kai_Branch{name=strings.clone(kai_shared_name(s,&b,buffer[:]),call.allocator),shared=true,here=b.here,protected=b.protected}
        if b.here {x.commit=api_kai_text(w,b.target,call)}
        append(out,x)
    }
}


kai_visibility :: proc(text:string) -> (authority.Visibility,bool) {
    return text=="public"?.Public:.Private,text=="private" || text=="public"
}

kai_directory_member :: proc(t:^remote.Machine,scope:authority.Invite_Scope,text:string) -> (who:authority.User,error:vcs.Error) {
    d:=remote.machine_directory(t,scope)
    for &m in d.members {
        if !strings.equal_fold(m.user.handle,strings.trim_prefix(text,"@")) &&
           (len(text)<ka.COMMIT_TEXT_MIN || !strings.has_prefix(ka.hex(m.user.id[:]),text)) {continue}
        if who.id!={} {return {},.Invalid_Argument}
        who=m.user
    }
    if who.id=={} {t.why="give a member's handle or user id";return {},.Invalid_Argument}
    return
}
