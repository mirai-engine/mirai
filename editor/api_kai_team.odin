package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// The kai.* methods of the team: this machine's names and its orgs on their
// servers (members, repositories, invites and tokens), joining one, the jobs
// that move changes with the org's server (publish, pull) and the locks of
// the project's files, through the procedures
// of cook/kai and kai/remote that `mirai kai` runs. A change of an org is
// asked of its server while the call waits and given back whole; a job runs
// on a thread of its own and its method says how it started, then kai.job
// how far it is. A failure says what failed and how to fix it.

Api_Kai_Member :: struct {
    key:string `mirai:"label=The first hex digits of its device key"`,
    name,device,role:string,
    you:bool `mirai:"label=This machine"`,
}
Api_Kai_Repository :: struct {
    id,name:string,
    access:string `mirai:"label=Who it is for: org (the org's members, by their role), public (those, and anyone reads it) or listed (the members it lists alone)"`,
    least:string `mirai:"optional,label=The least role in the org that counts in it, when it asks for one"`,
    role:string `mirai:"label=This machine's role in it: none, reader, writer or admin"`,
    roles:[]Api_Kai_Member `mirai:"optional,label=The members it lists with a role of their own, whatever theirs in the org: an admin's view"`,
    main:string `mirai:"label=The change main names, once its history is on this machine"`,
    main_state:string `mirai:"label=unpublished, on_server (published; its history comes with a pull) or here"`,
    bytes:i64 `mirai:"optional,label=Total file bytes of main's tree when known"`,
    linked:bool `mirai:"label=A workspace of this machine is one of it"`,
}
Api_Kai_Pending :: struct {
    id:string `mirai:"label=The first hex digits of its hash: what drop takes"`,
    name:string `mirai:"label=Who an invite is for, or what a token is for; empty when its maker did not say"`,
    role:string `mirai:"optional,label=Of an invite"`,
    scopes:[]string `mirai:"optional,label=Of a token: read, cache-read, cache-write"`,
    expires_seconds:i64 `mirai:"label=Seconds from now until it ends; 0 never"`,
}
Api_Kai_Server :: struct {
    state:string `mirai:"label=unknown (not asked since the editor started), connected or offline"`,
    host:string `mirai:"label=host:port of the org's server"`,
    answered_seconds:f64 `mirai:"optional,label=Seconds since it last answered; absent when it did not since the editor started"`,
    why:string `mirai:"optional,label=Why it is offline, or what it refused"`,
}
Api_Kai_Org :: struct {
    id,name,role:string,
    server:Api_Kai_Server,
    members:[]Api_Kai_Member,
    repositories:[]Api_Kai_Repository,
    invites:[]Api_Kai_Pending `mirai:"label=An admin's view: the invites nobody used yet"`,
    tokens:[]Api_Kai_Pending `mirai:"label=An admin's view"`,
}
Api_Kai_Orgs :: struct {
    name:string `mirai:"label=Of this machine's person; empty until kai.org names it"`,
    device:string,
    default_server:string `mirai:"label=The server kai.org new uses when it names none (MIRAI_KAI_SERVER); empty when none"`,
    orgs:[]Api_Kai_Org,
}
Api_Kai_Org_Params :: struct {
    name:string `mirai:"optional,label=With device: names this machine's person, which every org it makes or joins shows"`,
    device:string `mirai:"optional,label=With name: this machine's name, as Mac or Studio PC"`,
    new:string `mirai:"optional,label=Makes an org of this name on server, with this machine its admin"`,
    server:string `mirai:"optional,label=With new: the org's server, host:port#key as mirai kai serve prints it; none: default_server"`,
    operator:string `mirai:"optional,label=With new: the secret of who runs the server, in hex; none on a server open to anyone"`,
    org:string `mirai:"optional,label=The org, by its name or a prefix of its id; alone: lists only it"`,
    add:string `mirai:"optional,label=With org: adds the open project to it as a public, an org or a listed repository"`,
    repository:string `mirai:"optional,label=With org: a repository, by its name or a prefix of its id; with access, with member, or with remove"`,
    access:string `mirai:"optional,label=With repository: who it is for from now on, public, org or listed"`,
    least:string `mirai:"optional,label=With access: the least role in the org that counts in the repository; none: any. With hold: the least role that changes the path; none: nobody by role"`,
    hold:string `mirai:"optional,label=With repository: a path of it whose rule this sets, an admin's: who changes it, by least and members, through every publish; with remove: drops the rule"`,
    members:[]string `mirai:"optional,label=With hold: the members, by device name or a prefix of their key, that change the path"`,
    member:string `mirai:"optional,label=With org: a member, by its device name or a prefix of its key; with repository: its role there, whatever its role in the org"`,
    role:string `mirai:"optional,label=With member: none, reader, writer or admin"`,
    remove:bool `mirai:"optional,label=With member or repository: removes it from the org; with both: the member is in the repository what the org makes it"`,
    force:bool `mirai:"optional,label=With repository and remove: removes it though another repository mounts it where its bookmarks stand"`,
    forget:bool `mirai:"optional,label=With org: forgets it on this machine; it stays on its server"`,
}
Api_Kai_Invite_Params :: struct {
    org:string `mirai:"label=The org, by its name or a prefix of its id; alone: lists its invites"`,
    role:string `mirai:"optional,label=Makes an invite of this role: none (a member that reads only the repositories that list it), reader, writer or admin"`,
    person:string `mirai:"optional,label=With role: who it is for; none: whoever joins names itself"`,
    hours:int `mirai:"optional,min=1,max=720,label=With role: how long it holds; none: 72"`,
    drop:string `mirai:"optional,label=Drops the invite of this id, as the list gives it"`,
}
Api_Kai_Invite :: struct {
    invite:string `mirai:"label=What one machine joins with, once (kai.join): shown this once"`,
    invites:[]Api_Kai_Pending,
}
Api_Kai_Token_Params :: struct {
    org:string `mirai:"label=The org, by its name or a prefix of its id; alone: lists its tokens"`,
    scopes:[]string `mirai:"optional,label=Makes a token of these: read, cache-read, cache-write"`,
    label:string `mirai:"optional,label=With scopes: what it is for"`,
    days:int `mirai:"optional,min=1,max=366,label=With scopes: how long it holds; none: 30"`,
    drop:string `mirai:"optional,label=Drops the token of this id, as the list gives it"`,
}
Api_Kai_Token :: struct {
    token:string `mirai:"label=What its bearer gives the server: shown this once"`,
    tokens:[]Api_Kai_Pending,
}
Api_Kai_Join_Params :: struct {
    invite:string `mirai:"label=The invite's text, as kai.invite gave it"`,
}
Api_Kai_Joined :: struct {
    org:string,
    name:string,
}
Api_Kai_Job :: struct {
    kind:string `mirai:"label=none, publish, pull, switch or restore"`,
    state:string `mirai:"label=none, running, done, failed or cancelled"`,
    reason:string `mirai:"optional,label=Of a failure: stale (someone published meanwhile: kai.publish with retry), offline, unauthorized, conflicts, locked or other"`,
    why:string `mirai:"optional,label=Of a failure: what failed and how to fix it"`,
    said:string `mirai:"optional,label=What it did"`,
    change:string `mirai:"optional,label=The change it published or pulled, or the working copy it stood on"`,
    folder:string `mirai:"optional,label=Of a pull into a new folder, or of the launcher's publish and pull"`,
    chunks:i64 `mirai:"label=Chunks moved"`,
    bytes:i64 `mirai:"label=Of them, as files hold them"`,
    total:i64 `mirai:"label=Chunks to move in all, as known so far; 0 while unknown"`,
    bytes_per_second:f64,
    eta_seconds:f64 `mirai:"label=Seconds left, from the chunks left; 0 while unknown"`,
    seconds:f64 `mirai:"label=Since it began to move"`,
    source:string `mirai:"optional,label=What it moves with: server host:port"`,
    conflicts:int `mirai:"optional,label=Of a pull or a switch: files in conflict"`,
    offline:bool `mirai:"optional,label=Of a pull: the server did not answer, and it took what the last pull brought"`,
}
Api_Kai_Publish_Params :: struct {
    description:string `mirai:"optional,label=Describes the working change it closes"`,
    bookmark:string `mirai:"optional,label=The shared bookmark it moves; none: main"`,
    org:string `mirai:"optional,label=When the project is in no org yet: the org it goes into first"`,
    access:string `mirai:"optional,label=With org: who the repository is for, public (shows to anyone on the server's web view), listed (the members it lists alone) or org (the default)"`,
    retry:bool `mirai:"optional,label=Pulls main first: what a publish refused as stale does"`,
    revert:string `mirai:"optional,label=Alone or with bookmark: publishes a new change with the files the bookmark had at this change, a place kai.log lists in moves; the working copy stays as it is"`,
}
Api_Kai_Pull_Params :: struct {
    target:string `mirai:"optional,label=What the working copy takes: a shared bookmark or another machine's commit (person@device, as kai.bookmark lists it); none: main"`,
    org:string `mirai:"optional,label=With repository: pulls it into a new folder instead; the org, by its name or a prefix of its id"`,
    repository:string `mirai:"optional,label=With org: a repository of it, by its name or a prefix of its id"`,
    folder:string `mirai:"optional,label=With org and repository: where it goes: empty, not there yet, or a workspace a pull of it left; none: the projects screen's location"`,
}
Api_Kai_Lock :: struct {
    path:string,
    holder:string `mirai:"label=person@device, as the org names that machine; of a rule, who it lets change the path"`,
    mine:bool,
    rule:bool `mirai:"optional,label=An admin's rule of who changes the path, which no publish drops"`,
}
Api_Kai_Locks :: struct {
    locks:[]Api_Kai_Lock,
    stale:bool `mirai:"label=The server did not answer since they were read: they may be out of date"`,
    released:int `mirai:"optional,label=Of a release: locks it released"`,
}
Api_Kai_Mount :: struct {
    path:string,
    repository:string `mirai:"label=As the org names it"`,
    change:string `mirai:"label=The change of it the working copy pins"`,
    absent:bool `mirai:"label=Its files are not on disk: this device does not read the repository, or they did not come"`,
    file:bool `mirai:"label=One file of the repository stands at path"`,
}
Api_Kai_Mounts :: struct {
    mounts:[]Api_Kai_Mount,
    job:Api_Kai_Job `mirai:"optional,label=With path: the job that mounts or takes the mount out; kai.job says how it ended"`,
}
Api_Kai_Mount_Params :: struct {
    path:string `mirai:"optional,label=A project path: with repository, where it goes, holding nothing yet; with remove, the mount taken out. None: only lists the mounts"`,
    repository:string `mirai:"optional,label=With path: a repository of the project's org, by its name or a prefix of its id"`,
    at:string `mirai:"optional,label=With repository: what of it the mount pins, a shared bookmark or person@device; none: main"`,
    remove:bool `mirai:"optional,label=With path: takes the mount out, its files with it"`,
}
Api_Kai_Lock_Params :: struct {
    files:[]string `mirai:"optional,label=Project paths of the files it locks, as kai.status lists them; none, and no release: only lists the locks"`,
    release:bool `mirai:"optional,label=Releases the locks of files instead; with no files, every lock this device holds in the repository"`,
    force:bool `mirai:"optional,label=An admin's: takes the locks over from who holds them, or with release drops them whoever holds them"`,
}

@(private)
kai_team_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="kai.org",summary="This machine's names and its orgs as their servers said last, with each server's status, members, repositories, invites and tokens; names the person and the machine, makes an org on a server, adds the open project to one, removes a repository, sets a member's role or removes it, or forgets one on this machine, first when asked.",params=type_info_of(Api_Kai_Org_Params),result=type_info_of(Api_Kai_Orgs),run=api_kai_org})
    api_register(s,st,{name="kai.invite",summary="The invites of an org nobody used yet; makes one of a role for one machine, once, shown this once, or drops one, first when asked. An admin's.",params=type_info_of(Api_Kai_Invite_Params),result=type_info_of(Api_Kai_Invite),run=api_kai_invite})
    api_register(s,st,{name="kai.token",summary="The tokens of an org: what a build machine or a tool gives its server with no device key; makes one with its scopes, shown this once, or drops one, first when asked. An admin's.",params=type_info_of(Api_Kai_Token_Params),result=type_info_of(Api_Kai_Token),run=api_kai_token})
    api_register(s,st,{name="kai.join",summary="Joins the org of an invite on its server: this machine becomes the member the invite names.",params=type_info_of(Api_Kai_Join_Params),result=type_info_of(Api_Kai_Joined),run=api_kai_join})
    api_register(s,st,{name="kai.publish",summary="Starts publishing the working copy to main for the whole org: commits the working change, sends what the server lacks and moves main from where this machine saw it; a project in no org goes into one first. A publish that is refused (a file in conflict, main moved past it, anything) leaves the working change as it was; refused as stale, retry pulls main first. kai.job says how far it is and how it ended.",params=type_info_of(Api_Kai_Publish_Params),result=type_info_of(Api_Kai_Job),run=api_kai_publish})
    api_register(s,st,{name="kai.pull",summary="Starts bringing main, or target, from the org's server and taking it into the working copy: local edits and commits stay, and a file both sides changed is a conflict. With the server away it takes what the last pull brought, and says so. With org and repository it pulls that repository into a new folder instead: a workspace of it with the files of main. kai.job says how far it is.",params=type_info_of(Api_Kai_Pull_Params),result=type_info_of(Api_Kai_Job),run=api_kai_pull})
    api_register(s,st,{name="kai.job",summary="The job with the org's server that runs or ended last: what it is, chunks and bytes moved, its speed and time left, its server, and what it did or why it failed.",result=type_info_of(Api_Kai_Job),flags={.Read_Only},run=api_kai_job})
    api_register(s,st,{name="kai.cancel",summary="Stops the job that runs, keeping what it moved for the next one, or dismisses one that ended.",result=type_info_of(Api_Kai_Job),run=api_kai_cancel})
    api_register(s,st,{name="kai.lock",summary="The locks and rules of the project's paths in its org, as its server said last: who holds each. With files it takes their locks on the org's server first, on the version main has of each: nobody else publishes them until this device publishes them or releases them. With release it releases locks instead.",params=type_info_of(Api_Kai_Lock_Params),result=type_info_of(Api_Kai_Locks),run=api_kai_lock})
    api_register(s,st,{name="kai.mount",summary="The mounts of the working copy: repositories of the project's org at a path of it, each at the change the working copy pins, absent where this device does not read it. With path and repository it starts mounting one there; with path and remove it starts taking one out. A commit pins what changes in a mount, and a publish moves the mounted repository first.",params=type_info_of(Api_Kai_Mount_Params),result=type_info_of(Api_Kai_Mounts),run=api_kai_mount})
}

@(private)
api_kai_team :: proc(s:^Session,call:^api.Call) -> ^remote.Team {
    t,message:=kai_team_of(s)
    if t==nil {api.call_fail(call,api.SERVER_ERROR,message)}
    return t
}

// Fails the call with what the team says failed.
@(private)
api_kai_why :: proc(call:^api.Call,t:^remote.Team,e:vcs.Error) {
    why:=t.why!=""?t.why:vcs.error_text(e)
    api.call_fail(call,e==.Invalid_Argument?api.INVALID_PARAMS:api.SERVER_ERROR,why)
}

// The org text names (ka.org_find); the call fails otherwise.
@(private)
api_kai_org_find :: proc(call:^api.Call,t:^remote.Team,text:string) -> (org:vcs.Org_Id,ok:bool) {
    e:vcs.Error
    if org,e=ka.org_find(t,text);e!=.None {api_kai_why(call,t,e)}
    return org,e==.None
}

@(private)
api_kai_server_fill :: proc(t:^Kai_Team,org:vcs.Org_Id,host:string,call:^api.Call) -> (r:Api_Kai_Server) {
    STATES :: [Kai_Server_State]string{.Unknown="unknown",.Connected="connected",.Offline="offline"}
    states:=STATES
    r.host=strings.clone(host,call.allocator)
    server,ok:=kai_watch_server(&t.watch,org)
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
api_kai_pending_invites :: proc(list:[]ka.Invite_View,call:^api.Call) -> []Api_Kai_Pending {
    out:=make([]Api_Kai_Pending,len(list),call.allocator)
    now:=time.now()._nsec
    for &x,i in list {out[i]={id=ka.hex(x.hash[:4],call.allocator),name=x.name,role=ka.role_text(x.role),expires_seconds=max(x.expires-now,0)/i64(time.Second)}}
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
api_kai_orgs_fill :: proc(s:^Session,call:^api.Call,t:^remote.Team,only:vcs.Org_Id={}) {
    k:=s.kai.team
    r:=api.call_result(call,Api_Kai_Orgs)
    r.name=strings.clone(t.name,call.allocator)
    r.device=strings.clone(t.device,call.allocator)
    r.default_server=vcs.default_server(call.allocator)
    ids:=remote.team_org_ids(t)
    orgs:=make([dynamic]Api_Kai_Org,0,len(ids),call.allocator)
    MAIN_STATES :: [ka.Repo_Main_State]string{.Unpublished="unpublished",.Coming="on_server",.Here="here"}
    main_states:=MAIN_STATES
    for id in ids {
        if only!={} && id!=only {continue}
        v:ka.Org_View
        if ka.org_view(t,id,&v,call.allocator)!=.None {continue}
        o:=Api_Kai_Org{id=strings.clone(org_hex(id),call.allocator),name=v.name,role=v.role}
        o.server=api_kai_server_fill(k,id,v.server,call)
        o.members=make([]Api_Kai_Member,len(v.members),call.allocator)
        for m,i in v.members {
            key:=m.key
            o.members[i]={ka.hex(key[:4],call.allocator),m.name,m.device,ka.role_text(m.role),m.you}
        }
        o.repositories=make([]Api_Kai_Repository,len(v.repos),call.allocator)
        for x,i in v.repos {
            repo:=x.id
            roles:=make([]Api_Kai_Member,len(x.roles),call.allocator)
            for m,k in x.roles {
                key:=m.key
                roles[k]={ka.hex(key[:4],call.allocator),m.name,m.device,ka.role_text(m.role),m.you}
            }
            o.repositories[i]={ka.hex(repo[:],call.allocator),x.name,ka.access_text(x.access),x.least!=.None?ka.role_text(x.least):"",ka.role_text(x.role),roles,x.main,main_states[x.main_state],x.size.? or_else 0,x.linked}
        }
        o.invites=api_kai_pending_invites(v.invites,call)
        o.tokens=api_kai_pending_tokens(v.tokens,call)
        append(&orgs,o)
    }
    r.orgs=orgs[:]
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
        api.call_fail(call,api.SERVER_ERROR,"Kai closed while it asked the org's server: kai.org says what the org is now")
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

// Asks the org's server off the frames (kai_requests.odin). A call of the API
// waits for it on its connection and is called again once it ended, when
// api_kai_asked gives it; a gesture of the person returns, and the views say
// how it ended.
@(private)
api_kai_ask :: proc(s:^Session,call:^api.Call,params:Kai_Request_Params) {
    st:=api_state(s)
    person:=st!=nil && st.person
    ticket:u64
    if !person {
        if !call.can_wait {
            api.call_failf(call,api.INVALID_REQUEST,"%s asks the org's server and waits for its answer: send it in a request of its own, not in a batch",call.method.name)
            return
        }
        // Another request runs: this one is asked when the call is called again.
        if kai_request_busy(s) {
            call.waits=true
            return
        }
        s.kai.asked+=1
        ticket=s.kai.asked
    }
    if why:=kai_request_start(s,params,ticket);why!="" {
        api.call_fail(call,api.SERVER_ERROR,why)
        return
    }
    call.kept,call.waits=ticket,!person
}

@(private)
api_kai_org :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Org_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    if q,first:=api_kai_asked(s,call);!first {
        if q!=nil {api_kai_orgs_fill(s,call,t,q.org)}
        return
    }
    names:=p.name!="" || p.device!=""
    verbs:=int(names)+int(p.new!="")+int(p.add!="")+int(p.member!="" || p.repository!="")+int(p.forget)
    if verbs>1 {
        api.call_fail(call,api.INVALID_PARAMS,"name with device, new, add, member or repository and forget are given together: give one per call")
        return
    }
    if names {
        if p.org!="" {
            api.call_fail(call,api.INVALID_PARAMS,"name and device name this machine in every org: org does not go with them")
            return
        }
        if e:=remote.team_profile_set(t,strings.trim_space(p.name),strings.trim_space(p.device));e!=.None {
            api_kai_why(call,t,e)
            return
        }
        kai_team_wrote(s)
        api_kai_orgs_fill(s,call,t)
        return
    }
    if p.new=="" && (p.server!="" || p.operator!="") {
        api.call_fail(call,api.INVALID_PARAMS,"server and operator go with new")
        return
    }
    if p.member=="" && p.role!="" {
        api.call_fail(call,api.INVALID_PARAMS,"role goes with member")
        return
    }
    if p.remove && p.member=="" && p.repository=="" {
        api.call_fail(call,api.INVALID_PARAMS,"remove goes with member or repository")
        return
    }
    if p.new!="" {
        if p.org!="" {
            api.call_fail(call,api.INVALID_PARAMS,"new makes an org: org names one that is")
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
        api_kai_ask(s,call,{kind=.Org_New,server=server,text=strings.trim_space(p.new),operator=operator})
        return
    }
    if p.org=="" {
        if verbs>0 || p.remove {
            api.call_fail(call,api.INVALID_PARAMS,"name the org: its name or a prefix of its id")
            return
        }
        api_kai_orgs_fill(s,call,t)
        return
    }
    org,ok:=api_kai_org_find(call,t,p.org)
    if !ok {return}
    switch {
    case p.forget:
        if e:=remote.team_org_forget(t,org);e!=.None {
            api_kai_why(call,t,e)
            return
        }
        kai_team_wrote(s)
        api_kai_orgs_fill(s,call,t)
    case p.add!="":
        access,known:=ka.access_of(p.add)
        if !known {
            api.call_fail(call,api.INVALID_PARAMS,"add is public, org or listed: who the repository is for")
            return
        }
        if kai_workspace(s)==nil {
            api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
            return
        }
        api_kai_ask(s,call,{kind=.Org_Add,org=org,access={access=access}})
    case p.repository!="":
        repo,e:=ka.repo_find(t,org,p.repository)
        if e!=.None {
            api_kai_why(call,t,e)
            return
        }
        change:ka.Access_Change
        access,word:=ka.access_of(p.access)
        least,floor:=ka.role_of(p.least)
        role,given:=ka.role_of(p.role)
        if p.hold!="" {
            if p.member!="" || p.access!="" || p.role!="" || (p.least!="" && !floor) || (p.remove && (p.least!="" || len(p.members)>0)) {
                api.call_fail(call,api.INVALID_PARAMS,"hold goes with least and members, or with remove alone")
                return
            }
            paths,valid:=api_kai_paths(call,{p.hold})
            if !valid {return}
            keys:=make([]vcs.Key,len(p.members),context.temp_allocator)
            for name,i in p.members {
                m,me:=ka.member_find(t,org,name)
                if me!=.None {
                    api_kai_why(call,t,me)
                    return
                }
                keys[i]=m.key
            }
            api_kai_ask(s,call,{kind=.Rule,org=org,repo=repo.id,text=paths[0],role=least,keys=keys,flag=p.remove})
            return
        }
        if len(p.members)>0 {
            api.call_fail(call,api.INVALID_PARAMS,"members go with hold")
            return
        }
        switch {
        case p.member!="" && p.access=="" && p.least=="" && given!=p.remove && (p.role=="" || given):
            m,me:=ka.member_find(t,org,p.member)
            if me!=.None {
                api_kai_why(call,t,me)
                return
            }
            change.member=m.key
            if given {change.role=role}
        case p.member=="" && word && !p.remove && (p.least=="" || floor):
            change.access=access
            if floor {change.least=least}
        case p.member=="" && p.access=="" && p.least=="" && p.remove:
            api_kai_ask(s,call,{kind=.Repo_Remove,org=org,repo=repo.id,flag=p.force})
            return
        case:
            api.call_fail(call,api.INVALID_PARAMS,"repository goes with access (public, org or listed, and least: a role), with member and role or remove, or with remove alone; kai.pull with org and repository pulls one")
            return
        }
        api_kai_ask(s,call,{kind=.Repo_Access,org=org,repo=repo.id,access=change})
    case p.member!="":
        m,e:=ka.member_find(t,org,p.member)
        if e!=.None {
            api_kai_why(call,t,e)
            return
        }
        if p.remove {
            api_kai_ask(s,call,{kind=.Member_Remove,org=org,key=m.key})
            return
        }
        role,known:=ka.role_of(p.role)
        if !known {
            api.call_fail(call,api.INVALID_PARAMS,"role is none, reader, writer or admin")
            return
        }
        api_kai_ask(s,call,{kind=.Member_Set,org=org,key=m.key,role=role})
    case: api_kai_orgs_fill(s,call,t,org)
    }
}

@(private)
api_kai_invite :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Invite_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    r:=api.call_result(call,Api_Kai_Invite)
    org:vcs.Org_Id
    if q,first:=api_kai_asked(s,call);!first {
        if q==nil {return}
        org=q.org
        if q.asked.kind==.Invite {r.invite=strings.clone(string(q.secret[:q.secret_length]),call.allocator)}
    } else {
        ok:bool
        if org,ok=api_kai_org_find(call,t,p.org);!ok {return}
        if p.drop!="" && p.role!="" {
            api.call_fail(call,api.INVALID_PARAMS,"role makes an invite and drop drops one: give one per call")
            return
        }
        if p.role=="" && (p.person!="" || p.hours!=0) {
            api.call_fail(call,api.INVALID_PARAMS,"person and hours go with role")
            return
        }
        switch {
        case p.role!="":
            role,known:=ka.role_of(p.role)
            if !known {
                api.call_fail(call,api.INVALID_PARAMS,"role is none, reader, writer or admin")
                return
            }
            params,message:=kai_invite_params(org,role,strings.trim_space(p.person),p.hours)
            if message!="" {
                api.call_fail(call,api.INVALID_PARAMS,message)
                return
            }
            api_kai_ask(s,call,params)
            return
        case p.drop!="":
            hash,e:=ka.pending_find(t,org,p.drop,false)
            if e!=.None {
                api_kai_why(call,t,e)
                return
            }
            api_kai_ask(s,call,{kind=.Invite_Drop,org=org,hash=hash})
            return
        }
    }
    v:ka.Org_View
    if ka.org_view(t,org,&v,call.allocator)==.None {r.invites=api_kai_pending_invites(v.invites,call)}
}

// What Make invite and kai.invite ask: an invite of role to org for person
// (none: whoever joins names itself), good for hours (0: 72); message is why
// it is none. Made, it shows once in the Team view.
kai_invite_params :: proc(org:vcs.Org_Id,role:vcs.Role,person:string,hours:int) -> (params:Kai_Request_Params,message:string) {
    if hours<0 || hours>authority.INVITE_SECONDS_MAX/3600 {return {},fmt.tprintf("an invite holds 1 to %d hours",authority.INVITE_SECONDS_MAX/3600)}
    if person!="" && !vcs.name_valid(person) {return {},"a person's name has 1 to 64 bytes of UTF-8 without control characters"}
    return {kind=.Invite,org=org,role=role,text=person,seconds=hours>0?u32(hours*3600):remote.INVITE_SECONDS},""
}

// Keeps text, an invite or a token just made, for the Team view to show and copy.
@(private)
kai_secret_offer :: proc(k:^Kai_Team,org:vcs.Org_Id,text:string,token:bool,meta:string) {
    k.secret_length=copy(k.secret[:],text)
    k.secret_org,k.secret_token,k.secret_copied=org,token,false
    k.secret_meta_length=copy(k.secret_meta[:],meta)
}

@(private)
api_kai_token :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Token_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    r:=api.call_result(call,Api_Kai_Token)
    org:vcs.Org_Id
    if q,first:=api_kai_asked(s,call);!first {
        if q==nil {return}
        org=q.org
        if q.asked.kind==.Token {r.token=strings.clone(string(q.secret[:q.secret_length]),call.allocator)}
    } else {
        ok:bool
        if org,ok=api_kai_org_find(call,t,p.org);!ok {return}
        if p.drop!="" && len(p.scopes)>0 {
            api.call_fail(call,api.INVALID_PARAMS,"scopes make a token and drop drops one: give one per call")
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
            api_kai_ask(s,call,{kind=.Token,org=org,scopes=scopes,text=label,seconds=u32(days*24*3600)})
            return
        case p.drop!="":
            hash,e:=ka.pending_find(t,org,p.drop,true)
            if e!=.None {
                api_kai_why(call,t,e)
                return
            }
            api_kai_ask(s,call,{kind=.Token_Drop,org=org,hash=hash})
            return
        }
    }
    v:ka.Org_View
    if ka.org_view(t,org,&v,call.allocator)==.None {r.tokens=api_kai_pending_tokens(v.tokens,call)}
}

@(private)
api_kai_join :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Join_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    q,first:=api_kai_asked(s,call)
    if first {
        text:=strings.trim_space(p.invite)
        if text=="" {
            api.call_fail(call,api.INVALID_PARAMS,"paste an invite: it begins with " + remote.INVITE_MARK)
            return
        }
        api_kai_ask(s,call,{kind=.Join,text=text})
        return
    }
    if q==nil {return}
    o,_,_:=remote.team_org(t,q.org)
    r:=api.call_result(call,Api_Kai_Joined)
    r.org=strings.clone(org_hex(q.org),call.allocator)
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
    if j.kind==.Clone || j.kind==.Publish_Folder || j.kind==.Pull_Folder {r.folder=strings.clone(string(j.folder[:j.folder_length]),call.allocator)}
    if j.host_length>0 {r.source=fmt.aprintf("server %s",string(j.host[:j.host_length]),allocator=call.allocator)}
    if kai_job_busy(j) {return}
    // What the thread wrote is read once it ended.
    r.reason=reasons[j.reason]
    if state==.Failed {r.why=strings.clone(string(j.why[:j.why_length]),call.allocator)}
    if state==.Done {r.said=strings.clone(string(j.said[:j.said_length]),call.allocator)}
    r.change=strings.clone(string(j.change[:j.change_length]),call.allocator)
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

// The open project's workspace in an org, or the call fails with why not.
@(private)
api_kai_linked :: proc(s:^Session,call:^api.Call) -> (t:^remote.Team,l:remote.Link,ok:bool) {
    if t=api_kai_team(s,call);t==nil {return}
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
api_kai_pull :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Pull_Params)
    if p.org=="" && p.repository=="" && p.folder=="" {
        if _,_,ok:=api_kai_linked(s,call);!ok {return}
        api_kai_job_start(s,call,{kind=.Pull,bookmark=strings.trim_space(p.target)})
        return
    }
    if p.org=="" || p.repository=="" || p.target!="" {
        api.call_fail(call,api.INVALID_PARAMS,"a pull into a new folder takes org and repository, a folder or none, and no target")
        return
    }
    t:=api_kai_team(s,call)
    if t==nil {return}
    org,ok:=api_kai_org_find(call,t,p.org)
    if !ok {return}
    x,e:=ka.repo_find(t,org,p.repository)
    if e!=.None {
        api_kai_why(call,t,e)
        return
    }
    folder:=strings.trim_space(p.folder)
    if folder=="" {folder=kai_clone_folder(s,org,x.id,x.name)}
    if folder=="" {
        api.call_fail(call,api.INVALID_PARAMS,"give folder: where the repository goes (the projects screen has no location)")
        return
    }
    api_kai_job_start(s,call,{kind=.Clone,folder=folder,name=x.name,org=org,repo=x.id})
}

// What a publish is refused for (a file in conflict, main moved past the
// working copy, a reader's role) the job says: ka.publish checks it all
// before it closes the working change.
@(private)
api_kai_publish :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Publish_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    if kai_workspace(s)==nil {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    access,known:=ka.access_of(p.access)
    if p.access!="" && !known {
        api.call_fail(call,api.INVALID_PARAMS,"access is public, org or listed")
        return
    }
    if p.bookmark!="" && !vcs.bookmark_name_valid(p.bookmark) {
        api.call_failf(call,api.INVALID_PARAMS,"%q is no bookmark name: letters, digits, - _ . and / of at most %d bytes",p.bookmark,vcs.BOOKMARK_NAME_MAX)
        return
    }
    // What params a publish takes: org with the first one, and never after.
    _,linked:=remote.team_link_of(t,s.kai.state.project.workspace.repo.id)
    if !linked && p.org=="" {
        api.call_fail(call,api.INVALID_PARAMS,"the project is in no org yet: give org, and access public, org or listed")
        return
    }
    if linked && (p.org!="" || p.access!="") {
        api.call_fail(call,api.INVALID_PARAMS,"the project is in an org already: org and access go with its first publish; kai.org with repository changes who it is for")
        return
    }
    params:=Kai_Job_Params{kind=.Publish,bookmark=p.bookmark,description=strings.trim_space(p.description),retry=p.retry}
    if p.revert!="" {
        if p.description!="" || p.org!="" || p.retry {
            api.call_fail(call,api.INVALID_PARAMS,"revert goes alone or with bookmark: it publishes a change of its own")
            return
        }
        ok:bool
        if params.revision,ok=api_kai_revision(s,call,p.revert);!ok {return}
    }
    if p.org!="" {
        ok:bool
        if params.org,ok=api_kai_org_find(call,t,p.org);!ok {return}
        params.join,params.access=true,access
    }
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
        r.locks[i]={strings.clone(x.path,call.allocator),strings.clone(x.holder,call.allocator),x.mine,x.rule}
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

@(private)
api_kai_mount :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Mount_Params)
    t,_,ok:=api_kai_linked(s,call)
    if !ok {return}
    if p.path!="" {
        paths,valid:=api_kai_paths(call,{p.path})
        if !valid {return}
        if p.remove==(p.repository!="") || (p.remove && p.at!="") {
            api.call_fail(call,api.INVALID_PARAMS,"path goes with repository (and at), or with remove alone")
            return
        }
        if message:=kai_job_start(s,{kind=.Mount,paths=paths,name=strings.trim_space(p.repository),bookmark=strings.trim_space(p.at)});message!="" {
            api.call_fail(call,api.SERVER_ERROR,message)
            return
        }
    } else if p.repository!="" || p.at!="" || p.remove {
        api.call_fail(call,api.INVALID_PARAMS,"repository, at and remove go with path")
        return
    }
    r:=api.call_result(call,Api_Kai_Mounts)
    if p.path!="" {
        // The job holds the workspace: the list is the next call's.
        api_kai_job_of(&s.kai.team.job,&r.job,call)
        return
    }
    list:=make([dynamic]ka.Mount_View,context.temp_allocator)
    if e:=ka.mounts(&s.kai.state.project,t,&list);e!=.None {
        api_kai_why(call,t,e)
        return
    }
    r.mounts=make([]Api_Kai_Mount,len(list),call.allocator)
    for m,i in list {
        r.mounts[i]={strings.clone(m.path,call.allocator),strings.clone(m.repo,call.allocator),strings.clone(m.change,call.allocator),m.absent,m.file}
    }
}

// The names of the shared bookmarks that point at revision, apart by commas, in allocator.
kai_shared_names :: proc(s:^Session,revision:vcs.Revision,allocator:=context.temp_allocator) -> string {
    if s.kai==nil || s.kai.team==nil {return ""}
    names:=make([dynamic]string,context.temp_allocator)
    for b in s.kai.team.view.shared {
        if b.target==revision {append(&names,b.name)}
    }
    return strings.join(names[:],", ",allocator)
}

// What kai.bookmark lists of the project: its shared bookmarks after the
// workspace's own.
@(private)
api_kai_shared :: proc(s:^Session,call:^api.Call,out:^[dynamic]Api_Kai_Bookmark) {
    w:=kai_workspace(s)
    if s.kai.team==nil {return}
    for b in s.kai.team.view.shared {
        x:=Api_Kai_Bookmark{name=strings.clone(b.name,call.allocator),shared=true,here=b.here}
        if b.here {x.change=api_kai_text(w,b.target,call)}
        append(out,x)
    }
}
