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

// The kai.* methods of the team: this machine's profile, its orgs on their
// servers (members, repositories, invites and tokens), joining one, the jobs
// that move changes with the org's server (push, publish, pull, update,
// fetch, clone) and the locks of the project's files, through the procedures
// of cook/kai and kai/remote that `mirai kai` runs. A change of an org is
// asked of its server while the call waits and given back whole; a job runs
// on a thread of its own and its method says how it started, then kai.job
// how far it is. A failure says what failed and how to fix it.

Api_Kai_Profile_Params :: struct {
    name:string `mirai:"label=Your name, which every org you make or join shows"`,
    device:string `mirai:"label=This machine's name, as Mac or Studio PC"`,
}
Api_Kai_Member :: struct {
    key:string `mirai:"label=The first hex digits of its device key"`,
    name,device,role:string,
    you:bool `mirai:"label=This machine"`,
}
Api_Kai_Repository :: struct {
    id,name:string,
    public:bool,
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
    name:string `mirai:"label=Of this machine's person; empty until kai.profile"`,
    device:string,
    default_server:string `mirai:"label=The server kai.org new uses when it names none (MIRAI_KAI_SERVER); empty when none"`,
    orgs:[]Api_Kai_Org,
}
Api_Kai_Org_Params :: struct {
    new:string `mirai:"optional,label=Makes an org of this name on server, with this machine its admin"`,
    server:string `mirai:"optional,label=With new: the org's server, host:port#key as mirai kai serve prints it; none: default_server"`,
    operator:string `mirai:"optional,label=With new: the secret of who runs the server, in hex; none on a server open to anyone"`,
    org:string `mirai:"optional,label=The org, by its name or a prefix of its id; alone: lists only it"`,
    add:string `mirai:"optional,label=With org: adds the open project to it as a public or an org repository"`,
    repository:string `mirai:"optional,label=With org and remove: a repository, by its name or a prefix of its id"`,
    member:string `mirai:"optional,label=With org: a member, by its device name or a prefix of its key"`,
    role:string `mirai:"optional,label=With member: reader, writer or admin"`,
    remove:bool `mirai:"optional,label=With member or repository: removes it from the org"`,
    forget:bool `mirai:"optional,label=With org: forgets it on this machine; it stays on its server"`,
}
Api_Kai_Invite_Params :: struct {
    org:string `mirai:"label=The org, by its name or a prefix of its id; alone: lists its invites"`,
    role:string `mirai:"optional,label=Makes an invite of this role: reader, writer or admin"`,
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
    kind:string `mirai:"label=none, push, publish, pull, update, fetch or clone"`,
    state:string `mirai:"label=none, running, done, failed or cancelled"`,
    reason:string `mirai:"optional,label=Of a failure: stale (someone published meanwhile: kai.publish with retry), offline, unauthorized, conflicts, locked or other"`,
    why:string `mirai:"optional,label=Of a failure: what failed and how to fix it"`,
    said:string `mirai:"optional,label=What it did"`,
    change:string `mirai:"optional,label=The change it published, pushed or fetched"`,
    folder:string `mirai:"optional,label=Of a clone, or of the launcher's publish and update"`,
    chunks:i64 `mirai:"label=Chunks moved"`,
    bytes:i64 `mirai:"label=Of them, as files hold them"`,
    total:i64 `mirai:"label=Chunks to move in all, as known so far; 0 while unknown"`,
    bytes_per_second:f64,
    eta_seconds:f64 `mirai:"label=Seconds left, from the chunks left; 0 while unknown"`,
    seconds:f64 `mirai:"label=Since it began to move"`,
    source:string `mirai:"optional,label=What it moves with: server host:port"`,
    conflicts:int `mirai:"optional,label=Of an update: files in conflict"`,
    offline:bool `mirai:"optional,label=Of an update: the server did not answer, and it updated onto what the last pull brought"`,
    secrets:bool `mirai:"optional,label=Of a publish: the public repository shows files named like secrets (keys, credentials)"`,
}
Api_Kai_Publish_Params :: struct {
    description:string `mirai:"optional,label=Describes the working change it closes"`,
    bookmark:string `mirai:"optional,label=The shared bookmark it moves; none: main"`,
    org:string `mirai:"optional,label=When the project is in no org yet: the org it goes into first"`,
    visibility:string `mirai:"optional,label=With org: public (shows to anyone on the server's web view) or org (the default)"`,
    retry:bool `mirai:"optional,label=Updates from main first: what a publish refused as stale does"`,
}
Api_Kai_Fetch_Params :: struct {
    change:string `mirai:"label=The change whose files come: a change, a shared bookmark or person@device as kai.bookmarks lists it"`,
}
Api_Kai_Clone_Params :: struct {
    org:string `mirai:"label=The org, by its name or a prefix of its id"`,
    repository:string `mirai:"label=A repository of org, by its name or a prefix of its id"`,
    folder:string `mirai:"optional,label=Where it goes: empty, not there yet, or a workspace a pull of it left; none: the projects screen's location"`,
}
Api_Kai_Lock :: struct {
    path:string,
    holder:string `mirai:"label=person@device, as the org names that machine"`,
    mine:bool,
    expires_seconds:i64 `mirai:"label=Seconds from now until it ends by itself"`,
}
Api_Kai_Locks :: struct {
    locks:[]Api_Kai_Lock,
    stale:bool `mirai:"label=The server did not answer since they were read: they may be out of date"`,
    released:int `mirai:"optional,label=Of kai.unlock: locks it released"`,
}
Api_Kai_Lock_Params :: struct {
    files:[]string `mirai:"label=Project paths of the files, as kai.status lists them"`,
    steal:bool `mirai:"optional,label=An admin's: takes them from who holds them"`,
}
Api_Kai_Unlock_Params :: struct {
    files:[]string `mirai:"optional,label=Project paths of the files; none: every lock this device holds in the repository"`,
    force:bool `mirai:"optional,label=An admin's: releases them whoever holds them"`,
}

@(private)
kai_team_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="kai.profile",summary="Names the person of this machine and the machine, which every org it makes or joins shows.",params=type_info_of(Api_Kai_Profile_Params),result=type_info_of(Api_Kai_Orgs),run=api_kai_profile})
    api_register(s,st,{name="kai.org",summary="This machine's orgs as their servers said last, with each server's status, members, repositories, invites and tokens; makes one on a server, adds the open project to one, removes a repository, sets a member's role or removes it, or forgets one on this machine, first when asked.",params=type_info_of(Api_Kai_Org_Params),result=type_info_of(Api_Kai_Orgs),run=api_kai_org})
    api_register(s,st,{name="kai.invite",summary="The invites of an org nobody used yet; makes one of a role for one machine, once, shown this once, or drops one, first when asked. An admin's.",params=type_info_of(Api_Kai_Invite_Params),result=type_info_of(Api_Kai_Invite),run=api_kai_invite})
    api_register(s,st,{name="kai.token",summary="The tokens of an org: what a build machine or a tool gives its server with no device key; makes one with its scopes, shown this once, or drops one, first when asked. An admin's.",params=type_info_of(Api_Kai_Token_Params),result=type_info_of(Api_Kai_Token),run=api_kai_token})
    api_register(s,st,{name="kai.join",summary="Joins the org of an invite on its server: this machine becomes the member the invite names.",params=type_info_of(Api_Kai_Join_Params),result=type_info_of(Api_Kai_Joined),run=api_kai_join})
    api_register(s,st,{name="kai.push",summary="Starts backing up the newest commit on the org's server as this device's head: the org's machines see it, and main does not move. kai.job says how far it is.",result=type_info_of(Api_Kai_Job),run=api_kai_push})
    api_register(s,st,{name="kai.publish",summary="Starts publishing the working copy to main for the whole org: commits the working change, pushes what the server lacks and moves main from where this machine saw it; a project in no org goes into one first. Refused as stale (error data reason) while main moved past it: retry updates from main first. kai.job says how far it is.",params=type_info_of(Api_Kai_Publish_Params),result=type_info_of(Api_Kai_Job),run=api_kai_publish})
    api_register(s,st,{name="kai.pull",summary="Starts bringing main from the org's server: its refs, history and files; the working copy does not change. kai.job says how far it is.",result=type_info_of(Api_Kai_Job),run=api_kai_pull})
    api_register(s,st,{name="kai.update",summary="Starts a pull, then takes main into the working copy: local edits and commits stay, and a file both sides changed is a conflict. With the server away it updates onto what the last pull brought, and says so. kai.job says how far it is.",result=type_info_of(Api_Kai_Job),run=api_kai_update})
    api_register(s,st,{name="kai.fetch",summary="Starts bringing the files of a change from the org's server, so a checkout or a diff of it reads them. kai.job says how far it is.",params=type_info_of(Api_Kai_Fetch_Params),result=type_info_of(Api_Kai_Job),run=api_kai_fetch})
    api_register(s,st,{name="kai.clone",summary="Starts pulling a repository of an org into a new folder: the folder is a workspace of it with the files of main. kai.job says how far it is.",params=type_info_of(Api_Kai_Clone_Params),result=type_info_of(Api_Kai_Job),run=api_kai_clone})
    api_register(s,st,{name="kai.job",summary="The job with the org's server that runs or ended last: what it is, chunks and bytes moved, its speed and time left, its server, and what it did or why it failed.",result=type_info_of(Api_Kai_Job),flags={.Read_Only},run=api_kai_job})
    api_register(s,st,{name="kai.cancel",summary="Stops the job that runs, keeping what it moved for the next one, or dismisses one that ended.",result=type_info_of(Api_Kai_Job),run=api_kai_cancel})
    api_register(s,st,{name="kai.locks",summary="The locks of the project's files in its org, as its server said last: who holds each and until when.",result=type_info_of(Api_Kai_Locks),flags={.Read_Only},run=api_kai_locks})
    api_register(s,st,{name="kai.lock",summary="Takes the locks of files of the project on the org's server for 8 hours, or renews them: the org sees who edits what cannot merge. A publish releases them.",params=type_info_of(Api_Kai_Lock_Params),result=type_info_of(Api_Kai_Locks),run=api_kai_lock})
    api_register(s,st,{name="kai.unlock",summary="Releases locks of files of the project on the org's server.",params=type_info_of(Api_Kai_Unlock_Params),result=type_info_of(Api_Kai_Locks),run=api_kai_unlock})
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

// The org text names: its name, or a prefix of its id; the call fails otherwise.
@(private)
api_kai_org_find :: proc(s:^Session,call:^api.Call,t:^remote.Team,text:string) -> (org:vcs.Org_Id,ok:bool) {
    if text=="" {
        api.call_fail(call,api.INVALID_PARAMS,"name the org: its name or a prefix of its id, as kai.org lists it")
        return
    }
    found:=0
    for id in remote.team_org_ids(t) {
        o,_,e:=remote.team_org(t,id)
        if e!=.None {continue}
        if o.name==text || (len(text)>=4 && strings.has_prefix(org_hex(id),strings.to_lower(text,context.temp_allocator))) {
            org=id
            found+=1
        }
    }
    if found!=1 {
        api.call_failf(call,api.INVALID_PARAMS,"%q names %s org of this machine: kai.org lists them",text,found==0?"no":"more than one")
        return {},false
    }
    return org,true
}

// The index of what a text names in a list of ids in hex: a prefix of at
// least 4 hex digits of one alone; -1, the call failed.
@(private)
api_kai_hex_find :: proc(call:^api.Call,text,what:string,hexes:[]string) -> int {
    needle:=strings.to_lower(strings.trim_space(text),context.temp_allocator)
    found:=-1
    if len(needle)>=4 {
        for h,i in hexes {
            if !strings.has_prefix(h,needle) {continue}
            if found>=0 {
                api.call_failf(call,api.INVALID_PARAMS,"%q names several %ss: give more of its id",text,what)
                return -1
            }
            found=i
        }
    }
    if found<0 {api.call_failf(call,api.INVALID_PARAMS,"%q names no %s of the org: give at least 4 hex digits of an id the list gives",text,what)}
    return found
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
        out[i].scopes=kai_scopes_text(x.scopes,call.allocator)
    }
    return out
}

// The words of a token's scopes, as kai.token takes them.
kai_scopes_text :: proc(scopes:authority.Scopes,allocator:=context.temp_allocator) -> []string {
    words:=make([dynamic]string,0,3,allocator)
    if .Read in scopes {append(&words,"read")}
    if .Cache_Read in scopes {append(&words,"cache-read")}
    if .Cache_Write in scopes {append(&words,"cache-write")}
    return words[:]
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
            o.repositories[i]={ka.hex(repo[:],call.allocator),x.name,x.public,x.main,main_states[x.main_state],x.size.? or_else 0,x.linked}
        }
        o.invites=api_kai_pending_invites(v.invites,call)
        o.tokens=api_kai_pending_tokens(v.tokens,call)
        append(&orgs,o)
    }
    r.orgs=orgs[:]
}

@(private)
api_kai_profile :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Profile_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    if e:=remote.team_profile_set(t,strings.trim_space(p.name),strings.trim_space(p.device));e!=.None {
        api_kai_why(call,t,e)
        return
    }
    kai_team_wrote(s)
    api_kai_orgs_fill(s,call,t)
}

@(private)
api_kai_org :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Org_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    verbs:=int(p.new!="")+int(p.add!="")+int(p.member!="")+int(p.repository!="")+int(p.forget)
    if verbs>1 {
        api.call_fail(call,api.INVALID_PARAMS,"new, add, member, repository and forget are given together: give one per call")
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
        id,e:=remote.team_org_create(t,server,strings.trim_space(p.new),operator)
        if e!=.None {
            api_kai_why(call,t,e)
            return
        }
        kai_team_wrote(s)
        api_kai_orgs_fill(s,call,t,id)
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
    org,ok:=api_kai_org_find(s,call,t,p.org)
    if !ok {return}
    e:vcs.Error
    switch {
    case p.forget:
        e=remote.team_org_forget(t,org)
    case p.add!="":
        if p.add!="public" && p.add!="org" {
            api.call_fail(call,api.INVALID_PARAMS,"add is public or org: how the repository shows")
            return
        }
        if kai_workspace(s)==nil {
            api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
            return
        }
        _,e=ka.project_join(&s.kai.state.project,t,org,p.add=="public")
    case p.repository!="":
        if !p.remove {
            api.call_fail(call,api.INVALID_PARAMS,"repository goes with remove; kai.clone pulls one")
            return
        }
        o,_,_:=remote.team_org(t,org)
        ids:=make([]string,len(o.repos),context.temp_allocator)
        found:=-1
        for &r,i in o.repos {
            ids[i]=ka.hex(r.id[:])
            if r.name==p.repository {found=i}
        }
        if found<0 {found=api_kai_hex_find(call,p.repository,"repository",ids)}
        if found<0 {return}
        e=remote.team_repo_remove(t,org,o.repos[found].id)
    case p.member!="":
        o,_,_:=remote.team_org(t,org)
        keys:=make([]string,len(o.members),context.temp_allocator)
        found:=-1
        for &m,i in o.members {
            keys[i]=ka.hex(m.key[:])
            if m.device==p.member {
                if found>=0 {
                    api.call_failf(call,api.INVALID_PARAMS,"%q names several members: give a prefix of a key",p.member)
                    return
                }
                found=i
            }
        }
        if found<0 {found=api_kai_hex_find(call,p.member,"member",keys)}
        if found<0 {return}
        if p.remove {
            e=remote.team_member_remove(t,org,o.members[found].key)
        } else {
            role,known:=ka.role_of(p.role)
            if !known {
                api.call_fail(call,api.INVALID_PARAMS,"role is reader, writer or admin")
                return
            }
            m:=o.members[found]
            m.role=role
            e=remote.team_member_set(t,org,m)
        }
    }
    if e!=.None {
        api_kai_why(call,t,e)
        return
    }
    if verbs>0 {kai_team_wrote(s)}
    if p.forget {
        api_kai_orgs_fill(s,call,t)
        return
    }
    api_kai_orgs_fill(s,call,t,org)
}

// A session to the server of org for a change of it the team has no
// procedure for; the call failed when ok is false.
@(private)
api_kai_session :: proc(call:^api.Call,t:^remote.Team,org:vcs.Org_Id,se:^remote.Session) -> (server:string,ok:bool) {
    _,server_name,e:=remote.team_org(t,org)
    if e==.None {e=remote.team_connect(t,org,se)}
    if e!=.None {
        api_kai_why(call,t,e)
        return "",false
    }
    return server_name,true
}

@(private)
api_kai_invite :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Invite_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    org,ok:=api_kai_org_find(s,call,t,p.org)
    if !ok {return}
    if p.drop!="" && p.role!="" {
        api.call_fail(call,api.INVALID_PARAMS,"role makes an invite and drop drops one: give one per call")
        return
    }
    if p.role=="" && (p.person!="" || p.hours!=0) {
        api.call_fail(call,api.INVALID_PARAMS,"person and hours go with role")
        return
    }
    r:=api.call_result(call,Api_Kai_Invite)
    switch {
    case p.role!="":
        role,known:=ka.role_of(p.role)
        if !known {
            api.call_fail(call,api.INVALID_PARAMS,"role is reader, writer or admin")
            return
        }
        text,message,e:=kai_invite_make(s,org,role,strings.trim_space(p.person),p.hours)
        if message!="" {
            api.call_fail(call,e==.Invalid_Argument?api.INVALID_PARAMS:api.SERVER_ERROR,message)
            return
        }
        r.invite=strings.clone(text,call.allocator)
        kai_team_wrote(s)
    case p.drop!="":
        o,_,_:=remote.team_org(t,org)
        hashes:=make([]string,len(o.invites),context.temp_allocator)
        for &x,i in o.invites {hashes[i]=ka.hex(x.hash[:])}
        found:=api_kai_hex_find(call,p.drop,"invite",hashes)
        if found<0 {return}
        se:remote.Session
        server,connected:=api_kai_session(call,t,org,&se)
        if !connected {return}
        defer remote.session_close(&se)
        if e:=remote.invite_drop(&se,org,o.invites[found].hash);e!=.None {
            api_kai_why(call,t,remote.team_said(t,&se,e))
            return
        }
        remote.team_org_refresh(t,&se,org,server)
        kai_team_wrote(s)
    }
    v:ka.Org_View
    if ka.org_view(t,org,&v,call.allocator)==.None {r.invites=api_kai_pending_invites(v.invites,call)}
}

// Makes an invite of role to org for person (none: whoever joins names
// itself), good for hours (0: 72), and offers it once in the Team view: what
// kai.invite and Make invite give. message is why it failed, e what failed.
// The view is read again between frames: Make invite runs inside one.
kai_invite_make :: proc(s:^Session,org:vcs.Org_Id,role:vcs.Role,person:string,hours:int) -> (text,message:string,e:vcs.Error) {
    t,why:=kai_team_of(s)
    if t==nil {return "",why,.Missing}
    if hours<0 || hours>authority.INVITE_SECONDS_MAX/3600 {return "",fmt.tprintf("an invite holds 1 to %d hours",authority.INVITE_SECONDS_MAX/3600),.Invalid_Argument}
    if person!="" && !vcs.name_valid(person) {return "","a person's name has 1 to 64 bytes of UTF-8 without control characters",.Invalid_Argument}
    seconds:=u32(remote.INVITE_SECONDS)
    if hours>0 {seconds=u32(hours*3600)}
    if text,e=remote.team_invite(t,org,role,person,seconds);e!=.None {return "",t.why!=""?t.why:vcs.error_text(e),e}
    k:=s.kai.team
    title:=role==.Admin?"Admin":role==.Reader?"Reader":"Writer"
    kai_secret_offer(k,org,text,false,fmt.tprintf("%s invite%s · one machine, once, within %d hours · shown this once",title,person!=""?fmt.tprintf(" for %s",person):"",seconds/3600))
    kai_watch_ask(&k.watch)
    k.reread=true
    return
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
    org,ok:=api_kai_org_find(s,call,t,p.org)
    if !ok {return}
    if p.drop!="" && len(p.scopes)>0 {
        api.call_fail(call,api.INVALID_PARAMS,"scopes make a token and drop drops one: give one per call")
        return
    }
    if len(p.scopes)==0 && (p.label!="" || p.days!=0) {
        api.call_fail(call,api.INVALID_PARAMS,"label and days go with scopes")
        return
    }
    r:=api.call_result(call,Api_Kai_Token)
    if len(p.scopes)>0 || p.drop!="" {
        se:remote.Session
        server,connected:=api_kai_session(call,t,org,&se)
        if !connected {return}
        defer remote.session_close(&se)
        if len(p.scopes)>0 {
            scopes:authority.Scopes
            for word in p.scopes {
                switch word {
                case "read": scopes+={.Read}
                case "cache-read": scopes+={.Cache_Read}
                case "cache-write": scopes+={.Cache_Write}
                case:
                    api.call_failf(call,api.INVALID_PARAMS,"%q is no scope: read, cache-read or cache-write",word)
                    return
                }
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
            secret,e:=remote.token_make(&se,org,scopes,label,u32(days*24*3600))
            if e!=.None {
                api_kai_why(call,t,remote.team_said(t,&se,e))
                return
            }
            text:=remote.invite_text(server,org,secret,remote.TOKEN_MARK)
            r.token=strings.clone(text,call.allocator)
            kai_secret_offer(s.kai.team,org,text,true,fmt.tprintf("Token %s · %d days · shown this once",label,days))
        } else {
            o,_,_:=remote.team_org(t,org)
            hashes:=make([]string,len(o.tokens),context.temp_allocator)
            for &x,i in o.tokens {hashes[i]=ka.hex(x.hash[:])}
            found:=api_kai_hex_find(call,p.drop,"token",hashes)
            if found<0 {return}
            if e:=remote.token_drop(&se,org,o.tokens[found].hash);e!=.None {
                api_kai_why(call,t,remote.team_said(t,&se,e))
                return
            }
        }
        remote.team_org_refresh(t,&se,org,server)
        kai_team_wrote(s)
    }
    v:ka.Org_View
    if ka.org_view(t,org,&v,call.allocator)==.None {r.tokens=api_kai_pending_tokens(v.tokens,call)}
}

@(private)
api_kai_join :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Join_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    org,message:=kai_join(s,p.invite)
    if message!="" {
        api.call_fail(call,api.INVALID_PARAMS,message)
        return
    }
    kai_team_wrote(s)
    o,_,_:=remote.team_org(t,org)
    r:=api.call_result(call,Api_Kai_Joined)
    r.org=strings.clone(org_hex(org),call.allocator)
    r.name=strings.clone(o.name,call.allocator)
}

// Joins the org of an invite: the org, or why not. The view is read again
// between frames: Join runs inside one.
kai_join :: proc(s:^Session,invite:string) -> (org:vcs.Org_Id,message:string) {
    t:^remote.Team
    if t,message=kai_team_of(s);t==nil {return}
    text:=strings.trim_space(invite)
    if text=="" {return {},"paste an invite: it begins with " + remote.INVITE_MARK}
    e:vcs.Error
    if org,e=remote.team_join(t,text);e!=.None {return {},t.why!=""?t.why:vcs.error_text(e)}
    kai_watch_ask(&s.kai.team.watch)
    s.kai.team.reread=true
    return org,""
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
    if j.kind==.Clone || j.kind==.Publish_Folder || j.kind==.Update_Folder {r.folder=strings.clone(string(j.folder[:j.folder_length]),call.allocator)}
    if kai_job_busy(j) {return}
    // What the thread wrote is read once it ended.
    if j.host_length>0 {r.source=fmt.aprintf("server %s",string(j.host[:j.host_length]),allocator=call.allocator)}
    r.reason=reasons[j.reason]
    if state==.Failed {r.why=strings.clone(string(j.why[:j.why_length]),call.allocator)}
    if state==.Done {r.said=strings.clone(string(j.said[:j.said_length]),call.allocator)}
    r.change=strings.clone(string(j.change[:j.change_length]),call.allocator)
    r.conflicts,r.offline,r.secrets=int(j.conflicts),j.offline,j.secrets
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
api_kai_push :: proc(s:^Session,call:^api.Call) {
    if _,_,ok:=api_kai_linked(s,call);!ok {return}
    api_kai_job_start(s,call,{kind=.Push})
}

@(private)
api_kai_pull :: proc(s:^Session,call:^api.Call) {
    if _,_,ok:=api_kai_linked(s,call);!ok {return}
    api_kai_job_start(s,call,{kind=.Pull})
}

@(private)
api_kai_update :: proc(s:^Session,call:^api.Call) {
    if _,_,ok:=api_kai_linked(s,call);!ok {return}
    api_kai_job_start(s,call,{kind=.Update})
}

@(private)
api_kai_fetch :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Fetch_Params)
    if _,_,ok:=api_kai_linked(s,call);!ok {return}
    revision,found:=api_kai_revision(s,call,p.change)
    if !found {return}
    api_kai_job_start(s,call,{kind=.Fetch,revision=revision})
}

@(private)
api_kai_publish :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Publish_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    if kai_workspace(s)==nil {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    st:=s.kai.state
    if p.visibility!="" && p.visibility!="public" && p.visibility!="org" {
        api.call_fail(call,api.INVALID_PARAMS,"visibility is public or org")
        return
    }
    bookmark:=p.bookmark!=""?p.bookmark:ka.BOOKMARK_DEFAULT
    if !vcs.bookmark_name_valid(bookmark) {
        api.call_failf(call,api.INVALID_PARAMS,"%q is no bookmark name: letters, digits, - _ . and / of at most %d bytes",bookmark,vcs.BOOKMARK_NAME_MAX)
        return
    }
    _,linked:=remote.team_link_of(t,st.project.workspace.repo.id)
    params:=Kai_Job_Params{kind=.Publish,bookmark=bookmark,description=strings.trim_space(p.description),retry=p.retry}
    if !linked {
        if p.org=="" {
            api.call_fail(call,api.INVALID_PARAMS,"the project is in no org yet: give org, and visibility public or org")
            return
        }
        ok:bool
        if params.org,ok=api_kai_org_find(s,call,t,p.org);!ok {return}
        if role,member:=remote.team_role(t,params.org);!member || role<.Writer {
            api.call_fail(call,api.INVALID_PARAMS,"a reader of that org publishes nothing: an admin makes you a writer")
            return
        }
        params.join,params.public=true,p.visibility=="public"
    } else {
        if p.org!="" || p.visibility!="" {
            api.call_fail(call,api.INVALID_PARAMS,"the project is in an org already: org and visibility go with its first publish")
            return
        }
        // Main moved past the working copy, as the server said last: a publish would drop it.
        if !p.retry && bookmark==ka.BOOKMARK_DEFAULT {
            if state:=ka.project_sync_state(&s.store,t,s.project_root);ka.sync_behind(state.sync) {
                why:="someone published main meanwhile, and this working copy does not hold it: kai.publish with retry updates from main first, then publishes"
                kai_job_refuse(s,.Publish,.Stale,why)
                api.call_fail(call,api.NOT_NOW,why,`{"reason":"stale","fix":"kai.publish"}`)
                return
            }
        }
    }
    api_kai_job_start(s,call,params)
}

@(private)
api_kai_clone :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Clone_Params)
    t:=api_kai_team(s,call)
    if t==nil {return}
    org,ok:=api_kai_org_find(s,call,t,p.org)
    if !ok {return}
    o,_,_:=remote.team_org(t,org)
    ids:=make([]string,len(o.repos),context.temp_allocator)
    found:=-1
    for &x,i in o.repos {
        ids[i]=ka.hex(x.id[:])
        if x.name==p.repository {found=i}
    }
    if found<0 {found=api_kai_hex_find(call,p.repository,"repository",ids)}
    if found<0 {return}
    x:=o.repos[found]
    folder:=strings.trim_space(p.folder)
    if folder=="" {folder=kai_clone_folder(s,org,x.id,x.name)}
    if folder=="" {
        api.call_fail(call,api.INVALID_PARAMS,"give folder: where the repository goes (the projects screen has no location)")
        return
    }
    api_kai_job_start(s,call,{kind=.Clone,folder=folder,name=x.name,org=org,repo=x.id})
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
    now:=time.now()._nsec
    r.stale=t.view.locks_stale
    r.locks=make([]Api_Kai_Lock,len(t.view.locks),call.allocator)
    for x,i in t.view.locks {
        r.locks[i]={strings.clone(x.path,call.allocator),strings.clone(x.holder,call.allocator),x.mine,max(x.expires-now,0)/i64(time.Second)}
    }
}

@(private)
api_kai_locks :: proc(s:^Session,call:^api.Call) {
    if s.kai==nil || s.kai.state==nil {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    api_kai_locks_fill(s,call)
}

// The paths of files as the project names them, or the call fails.
@(private)
api_kai_paths :: proc(call:^api.Call,files:[]string) -> (paths:[]string,ok:bool) {
    out:=make([dynamic]string,0,len(files),context.temp_allocator)
    for f in files {
        path:=strings.trim_space(f)
        if path=="" || len(path)>vcs.PATH_MAX || strings.contains(path,"\\") || strings.has_prefix(path,"/") || strings.contains(path,"..") {
            api.call_failf(call,api.INVALID_PARAMS,"%q is no project path: a path from the project's folder with /, as kai.status lists it",f)
            return
        }
        append(&out,path)
    }
    return out[:],true
}

@(private)
api_kai_lock :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Lock_Params)
    if len(p.files)==0 {
        api.call_fail(call,api.INVALID_PARAMS,"files names what to lock")
        return
    }
    paths,valid:=api_kai_paths(call,p.files)
    if !valid {return}
    t,_,ok:=api_kai_linked(s,call)
    if !ok {return}
    for path in paths {
        if _,e:=ka.lock(&s.kai.state.project,t,path,p.steal);e!=.None {
            // Who holds it shows in the views from now on.
            api_kai_why(call,t,e)
            kai_locks_moved(s)
            return
        }
    }
    kai_locks_moved(s)
    api_kai_locks_fill(s,call)
}

@(private)
api_kai_unlock :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Unlock_Params)
    paths,valid:=api_kai_paths(call,p.files)
    if !valid {return}
    t,_,ok:=api_kai_linked(s,call)
    if !ok {return}
    released,e:=ka.unlock(&s.kai.state.project,t,paths,p.force)
    if e!=.None {
        api_kai_why(call,t,e)
        return
    }
    kai_locks_moved(s)
    api_kai_locks_fill(s,call,released)
}

// After a lock moved here: the locks are read again before the views show them.
@(private)
kai_locks_moved :: proc(s:^Session) {
    t:=s.kai.team
    if t==nil {return}
    st:=s.kai.state
    l,e:=ka.project_of(&st.project,&t.team)
    if e!=.None {return}
    list:=make([dynamic]ka.Lock_View,context.temp_allocator)
    if ka.locks(&st.project,&t.team,&list)==.None {kai_watch_locks_set(&t.watch,l,list[:])}
    kai_team_read(s)
    kai_read(s)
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

// What kai.bookmarks lists of the project: its shared bookmarks after the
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
