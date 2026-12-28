package remote

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// The active account and local links are private machine notes. Cached
// documents are Told records so the store keeps the referenced history.
LINK_PREFIX :: "repo-"
TEAM_PREFIX :: "team-"
REFS_PREFIX :: "refs-"
LOGIN :: "login"
TOKEN_MARK :: "kait"   // and a token's
INVITE_SECONDS :: 72*3600

Machine :: struct {
    store:^store.Store,
    identity:kai.Identity,
    server,handle:string,
    user_id:kai.Principal_Id,
    name:string,
    device:string,     // of this machine
    why:string,        // what the last failure was and how to fix it, in the temp allocator
    generation:u64,    // atomic: moves whenever what a server said changes here
    cancel:^bool,      // set by another thread: ends the waits of the sessions the machine opens with no cancel of their own
    allocator:runtime.Allocator,
}

// A remote repository a local repository is a workspace of.
Link :: struct {local,repo:kai.Repo_Id,server:string}

// Opens the Kai state of the machine whose store is s, making its key the
// first time.
machine_open :: proc(t:^Machine,s:^store.Store,allocator:=context.allocator) -> kai.Error {
    t^={store=s,allocator=allocator}
    identity,e:=kai.machine_identity(s)
    if e!=.None {return machine_fail(t,e,"the device key at the root of the store does not read: give this user access to the store's folder")}
    t.identity=identity
    texts:=make([dynamic]string,context.temp_allocator)
    if le:=kai.note_get(s,LOGIN,&texts);le==.None {
        if len(texts)!=5 || !kai.hex_parse(texts[1],t.user_id[:]) {return .Corrupt}
        return machine_names(t,texts[3],texts[4],texts[0],texts[2])
    } else if le!=.Missing {return le}
    clear(&texts)
    if kai.note_get(s,kai.PROFILE_NAME,&texts)==.None && len(texts)==2 {return machine_names(t,texts[0],texts[1])}
    return .None
}

@(private)
machine_names :: proc(t:^Machine,name,device:string,server:="",handle:="") -> kai.Error {
    n,ne:=strings.clone(name,t.allocator)
    d,de:=strings.clone(device,t.allocator)
    if ne!=nil || de!=nil {
        delete(n,t.allocator)
        delete(d,t.allocator)
        return .Out_Of_Memory
    }
    if server!="" {
        next,se:=strings.clone(server,t.allocator)
        h,he:=strings.clone(handle,t.allocator)
        if se!=nil || he!=nil {
            delete(next,t.allocator)
            delete(h,t.allocator)
            delete(n,t.allocator)
            delete(d,t.allocator)
            return .Out_Of_Memory
        }
        delete(t.server,t.allocator)
        delete(t.handle,t.allocator)
        t.server,t.handle=next,h
    }
    delete(t.name,t.allocator)
    delete(t.device,t.allocator)
    t.name,t.device=n,d
    return .None
}

machine_close :: proc(t:^Machine) {
    delete(t.server,t.allocator)
    delete(t.handle,t.allocator)
    delete(t.name,t.allocator)
    delete(t.device,t.allocator)
    crypto.zero_explicit(&t.identity,size_of(kai.Identity))
    t^={}
}

@(private)
machine_fail :: proc(t:^Machine,e:kai.Error,why:string) -> kai.Error {
    t.why=why
    return e
}

// What a call of a session failed with, as the machine says it.
machine_said :: proc(t:^Machine,l:^Session,e:kai.Error) -> kai.Error {
    if e!=.None {t.why=strings.clone(session_why(l,e),context.temp_allocator)}
    return e
}

// Names the person and this machine, which every team it makes or joins lists.
machine_profile_set :: proc(t:^Machine,name,device:string) -> kai.Error {
    if !kai.name_valid(name) || !kai.name_valid(device) {return machine_fail(t,.Invalid_Argument,"a name has 1 to 64 bytes of UTF-8 without control characters: type your name and this machine's")}
    kai.note_set(t.store,kai.PROFILE_NAME,{name,device}) or_return
    return machine_names(t,name,device)
}

// --- Teams ---

@(private)
team_name :: proc(team:kai.Team_Id) -> string {
    hex:[32]u8
    return strings.concatenate({TEAM_PREFIX,kai.team_ref_name(team,&hex)},context.temp_allocator)
}

@(private)
refs_name :: proc(repo:kai.Repo_Id) -> string {return cached_name(REFS_PREFIX,repo)}

@(private)
cached_name :: proc(prefix:string,id:$T) -> string {
    r:=id
    b:[32]u8
    return strings.concatenate({prefix,kai.hex_text(r[:],b[:])},context.temp_allocator)
}

@(private)
cached_ids :: proc(t:^Machine,prefix:string,$T:typeid) -> []T {
    out:=make([dynamic]T,context.temp_allocator)
    refs,_:=store.ref_list(t.store,kai.SERVER_NAMESPACE,context.temp_allocator)
    for ref in refs {
        if !strings.has_prefix(ref.name,prefix) {continue}
        id:T
        if kai.hex_parse(ref.name[len(prefix):],id[:]) {append(&out,id)}
    }
    return out[:]
}

machine_team_ids :: proc(t:^Machine) -> []kai.Team_Id {return cached_ids(t,TEAM_PREFIX,kai.Team_Id)}
machine_repo_ids :: proc(t:^Machine) -> []kai.Repo_Id {return cached_ids(t,"repo-",kai.Repo_Id)}

// A team as its server said it last, and that server (host:port#key), in
// allocator: Missing when this machine is in no such team.
machine_team :: proc(t:^Machine,id:kai.Team_Id,allocator:=context.temp_allocator,
                 usage:^kai.Team_Usage=nil) -> (o:authority.Team,server:string,error:kai.Error) {
    _,doc,e:=kai.told_get(t.store,team_name(id),allocator)
    if e!=.None {return {},"",e}
    r:=kai.Reader{data=doc}
    server=kai.read_sized(&r)
    held:=kai.read_value(&r,kai.Team_Usage)
    if usage!=nil {usage^=held}
    if r.short {return {},"",.Corrupt}
    ae:authority.Error
    if o,ae=authority.team_of_bytes(doc[r.at:],allocator);ae!=.None || o.id!=id {return {},"",.Corrupt}
    return o,server,.None
}

// The server of a team this machine is in (host:port#key), in the temp
// allocator. It is read alone, so a copy of the team another version of Kai
// kept still says whom to ask for a new one.
machine_server :: proc(t:^Machine,id:kai.Team_Id) -> (server:string,error:kai.Error) {
    _,doc:=kai.told_get(t.store,team_name(id)) or_return
    r:=kai.Reader{data=doc}
    server=kai.read_sized(&r)
    return server,r.short?.Corrupt:.None
}

machine_role :: proc(t:^Machine,id:kai.Repo_Id) -> (role:kai.Role,member:bool) {
    x,e:=machine_repo(t,id)
    if e!=.None {return}
    inherited:kai.Role
    if x.owner.kind==.Team {
        o,_,_:=machine_team(t,kai.Team_Id(x.owner.id))
        inherited=authority.team_role(&o,t.user_id)
    }
    role=authority.repo_grant(&x,t.user_id,inherited)
    member=role!=.None
    if !member && x.visibility==.Public {role=.Reader}
    return
}

@(private)
machine_team_keep :: proc(t:^Machine,id:kai.Team_Id,server:string,doc:[]u8,
                      usage:kai.Team_Usage) -> kai.Error {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,server)
    kai.write_value(&w,usage)
    kai.write_bytes(&w,doc)
    if w.failed {return .Out_Of_Memory}
    kai.told_set(t.store,team_name(id),nil,w.data[:]) or_return
    sync.atomic_add(&t.generation,1)
    return .None
}

machine_connect :: proc(t:^Machine,l:^Session,cancel:^bool=nil,within:time.Duration=0) -> kai.Error {
    return machine_dial(t,t.server,l,cancel,within)
}

machine_dial :: proc(t:^Machine,server:string,l:^Session,cancel:^bool=nil,within:time.Duration=0) -> kai.Error {
    #partial switch e:=session_open(l,server,t.identity,cancel!=nil?cancel:t.cancel,t.allocator,within);e {
    case .None: return .None
    case .Invalid_Argument: return machine_fail(t,e,"a server is named host:port#key, as "+kai.PROGRAM+" serve prints it")
    case .Unauthorized: return machine_fail(t,e,fmt.tprintf("what answers at %s is not that server: check its name (host:port#key) with who runs it",server_host(server)))
    case .Version: return machine_fail(t,e,fmt.tprintf("the server at %s runs another version of Kai than this machine: update "+kai.PRODUCT+" on one of them, so both run the same",server_host(server)))
    case: return machine_fail(t,.Unreachable,fmt.tprintf("the server at %s does not answer: check the network; what needs no server (commit, undo, a pull of what an earlier one brought) goes on",server_host(server)))
    }
}

// The host:port of a server's name.
server_host :: proc(server:string) -> string {
    if cut:=strings.index_byte(server,'#');cut>=0 {return server[:cut]}
    return server
}

// Reads a team from its server and keeps what it said.
machine_team_refresh :: proc(t:^Machine,l:^Session,team:kai.Team_Id,server:string) -> (o:authority.Team,error:kai.Error) {
    doc:[]u8
    o,doc,error=team_read(l,team)
    if error!=.None {return {},machine_said(t,l,error)}
    usage:kai.Team_Usage
    if authority.team_role(&o,t.user_id)!=.None {usage,_=team_usage(l,team)}
    machine_team_keep(t,team,server,doc,usage) or_return
    machine_directory_refresh(t,l,{.Team,([16]u8)(team)}) or_return
    return o,.None
}

quota_warning :: proc(used,limit:i64) -> string {
    if limit<=0 {return ""}
    if used>limit {return "Over quota"}
    if used==limit {return "Quota reached"}
    if used>=limit-limit/10 {return "90% used"}
    if used>=limit-(limit/10*3+limit%10*3/10) {return "70% used"}
    return ""
}

// The text of a token: its server, its team and its secret, all a machine
// needs to join.
token_text :: proc(server:string,team:kai.Team_Id,secret:[32]u8,mark:=TOKEN_MARK) -> string {
    o,x:=team,secret
    bytes:=make([dynamic]u8,context.temp_allocator)
    append(&bytes,..o[:])
    append(&bytes,..x[:])
    append(&bytes,..transmute([]u8)server)
    return strings.concatenate({mark,kai.base32_encode(bytes[:])},context.temp_allocator)
}

// What token_text wrote; ok false for a text that is none.
token_parse :: proc(text:string,mark:=TOKEN_MARK) -> (server:string,team:kai.Team_Id,secret:[32]u8,ok:bool) {
    trimmed:=strings.trim_space(text)
    if !strings.has_prefix(trimmed,mark) {return}
    bytes,decoded:=kai.base32_decode(trimmed[len(mark):])
    if !decoded || len(bytes)<=48 {return}
    copy(team[:],bytes[:16])
    copy(secret[:],bytes[16:48])
    server=string(bytes[48:])
    if _,_,valid:=kai.server_parse(server);!valid {return "",{},{},false}
    return server,team,secret,true
}

// --- Refs ---

// The branches and device heads of a repository as its server said them
// last, in allocator. Missing when this machine never read them.
machine_refs :: proc(t:^Machine,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (refs:authority.Refs,error:kai.Error) {
    _,doc,e:=kai.told_get(t.store,refs_name(repo),allocator)
    if e!=.None {return {},e}
    ae:authority.Error
    if refs,ae=authority.refs_of_bytes(doc,allocator);ae!=.None {return {},.Missing}
    return refs,.None
}

// Where the branch name of a repository is, as its server said last.
machine_branch :: proc(t:^Machine,repo:kai.Repo_Id,name:string) -> (target:kai.Revision,ok:bool) {
    refs,e:=machine_refs(t,repo)
    if e!=.None {return}
    target=authority.refs_branch(&refs,name)
    return target,target!={}
}

// Reads the refs of a repository from its server, brings the history of what
// they name (every commit and folder, no file) and keeps what it said: after
// it a log, a status against main and a pull's merge need no server.
machine_refs_sync :: proc(t:^Machine,l:^Session,repo:kai.Repo_Id) -> (refs:authority.Refs,error:kai.Error) {
    doc:[]u8
    refs,doc,error=refs_read(l,repo)
    if error!=.None {return {},machine_said(t,l,error)}
    have:=make([dynamic]kai.Revision,context.temp_allocator)
    if held,_,e:=kai.told_get(t.store,refs_name(repo));e==.None {
        for r in held {
            if store.chunk_has(t.store,r) {append(&have,r)}
        }
    }
    targets:=make([dynamic]kai.Revision,context.temp_allocator)
    for b in refs.branches {append(&targets,b.target)}
    for h in refs.heads {append(&targets,h.target)}
    for target in targets {
        span:=kai.span_make()
        kai.span_skip(t.store,&span,have[:])
        kai.span_history(t.store,&span,{target})
        if len(span.missing)>0 {
            if e:=pull_graph(l,t.store,repo,target,have[:]);e!=.None {return {},machine_said(t,l,e)}
        }
        append(&have,target)
    }
    kai.told_set(t.store,refs_name(repo),targets[:],doc) or_return
    sync.atomic_add(&t.generation,1)
    return refs,.None
}

// Takes the heads of this device at ended, and the branch name, out of what
// the server said last: before it is asked to end them, since its answer and
// the reading after it may be lost. Only machine_refs_sync brings back one it
// still keeps.
machine_refs_end :: proc(t:^Machine,repo:kai.Repo_Id,ended:[]kai.Revision,branch:="") -> kai.Error {
    named,_,e:=kai.told_get(t.store,refs_name(repo))
    if e!=.None {return e==.Missing?.None:e}
    refs:=machine_refs(t,repo) or_return
    #reverse for h,i in refs.heads {
        if h.key==t.identity.key && slice.contains(ended,h.target) {ordered_remove(&refs.heads,i)}
    }
    #reverse for b,i in refs.branches {
        if b.name==branch {ordered_remove(&refs.branches,i)}
    }
    doc,ae:=authority.refs_bytes(&refs)
    if ae!=.None {return .Out_Of_Memory}
    kai.told_set(t.store,refs_name(repo),named,doc) or_return
    sync.atomic_add(&t.generation,1)
    return .None
}

// --- Links ---

// Makes the local repository a workspace of a remote repository.
machine_link :: proc(t:^Machine,l:Link) -> kai.Error {
    name:[len(LINK_PREFIX)+32]u8
    if l.local=={} || l.repo=={} {return .Invalid_Argument}
    server:=l.server!=""?l.server:t.server
    if _,_,ok:=kai.server_parse(server);!ok {return .Invalid_Argument}
    return kai.note_set(t.store,link_name(l.local,&name),{cached_name("",l.repo),server})
}

// Ends the link of the local repository to a remote repository, as its
// last workspace leaves this machine; nothing when it had none.
machine_unlink :: proc(t:^Machine,local:kai.Repo_Id) -> kai.Error {
    name:[len(LINK_PREFIX)+32]u8
    if e:=store.ref_remove(t.store,kai.MACHINE_NAMESPACE,link_name(local,&name));e!=.None && e!=.Missing {return machine_fail(t,kai.store_error(e),"the store refused to drop the link: give this user access to the store")}
    return kai.store_error(store.commit(t.store))
}

// The remote repository the local repository is a workspace of.
machine_link_of :: proc(t:^Machine,local:kai.Repo_Id) -> (l:Link,ok:bool) {
    name:[len(LINK_PREFIX)+32]u8
    texts:=make([dynamic]string,context.temp_allocator)
    if kai.note_get(t.store,link_name(local,&name),&texts)!=.None || len(texts)!=2 || !kai.hex_parse(texts[0],l.repo[:]) {return}
    l.local,l.server=local,texts[1]
    return l,true
}

// Every link of this machine, in the temp allocator.
machine_links :: proc(t:^Machine) -> []Link {
    out:=make([dynamic]Link,context.temp_allocator)
    refs,_:=store.ref_list(t.store,kai.MACHINE_NAMESPACE,context.temp_allocator)
    for ref in refs {
        if !strings.has_prefix(ref.name,LINK_PREFIX) {continue}
        l:Link
        if !kai.hex_parse(ref.name[len(LINK_PREFIX):],l.local[:]) {continue}
        if x,ok:=machine_link_of(t,l.local);ok {append(&out,x)}
    }
    return out[:]
}

@(private)
link_name :: proc(local:kai.Repo_Id,buffer:^[len(LINK_PREFIX)+32]u8) -> string {
    copy(buffer[:],LINK_PREFIX)
    r:=local
    kai.hex_text(r[:],buffer[len(LINK_PREFIX):])
    return string(buffer[:])
}

// Resumes the account of server this device is of: Unauthorized, with nothing
// made, when it is of none.
machine_resume :: proc(t:^Machine,server:string) -> kai.Error {
    l:Session
    machine_dial(t,server,&l) or_return
    defer session_close(&l)
    if _,e:=user_read(&l);e==.Unauthorized || e==.Missing {
        return machine_fail(t,.Unauthorized,fmt.tprintf("this device has no account on %s: "+kai.PROGRAM+" login joins yours, or "+kai.PROGRAM+" signup --handle <name> makes one",server_host(server)))
    } else if e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

// Makes a new account of server with this device in it, and only that: code
// gives the account back, no server says it again, and whoever calls keeps or
// shows it before machine_resume takes the account. It is in the temp
// allocator. A device that is of an account already makes none: Invalid_Argument.
machine_register :: proc(t:^Machine,server,handle,name,device:string,operator:=[32]u8{}) -> (code:string,error:kai.Error) {
    l:Session
    machine_dial(t,server,&l) or_return
    defer session_close(&l)
    a,e:=user_read(&l)
    if e==.None {
        return "",machine_fail(t,.Invalid_Argument,fmt.tprintf("this device is of the account @%s on %s already: "+kai.PROGRAM+" login resumes it",a.user.handle,server_host(server)))
    }
    if e!=.Unauthorized && e!=.Missing {return "",machine_said(t,&l,e)}
    made,re:=user_register(&l,handle,name,device,operator)
    if re!=.None {return "",machine_said(t,&l,re)}
    return made.recovery_code,.None
}

machine_refresh :: proc(t:^Machine,l:^Session) -> kai.Error {
    a,e:=user_read(l)
    if e!=.None {return machine_said(t,l,e)}
    u:=a.user
    device:string
    for d in u.devices {if d.key==t.identity.key && !d.revoked {device=d.name}}
    if device=="" {return .Unauthorized}
    doc,de:=authority.user_public_bytes(&u)
    if de!=.None {return .Corrupt}
    // A refresh replaces the active account's membership cache. Local
    // workspaces and their server-qualified links survive an account change.
    switching:=t.server!=l.server || t.user_id!=u.id
    for team in machine_team_ids(t) {
        if switching || !slice.contains(a.teams,team) {
            kai.told_remove(t.store,team_name(team)) or_return
            kai.told_remove(t.store,directory_name({.Team,([16]u8)(team)})) or_return
        }
    }
    for repo in machine_repo_ids(t) {
        if switching || !slice.contains(a.repos,repo) {
            kai.told_remove(t.store,cached_name("repo-",repo)) or_return
            kai.told_remove(t.store,refs_name(repo)) or_return
            kai.told_remove(t.store,directory_name({.Repo,([16]u8)(repo)})) or_return
        }
    }
    if switching && t.user_id!={} {kai.told_remove(t.store,cached_name("user-",t.user_id)) or_return}
    kai.told_set(t.store,cached_name("user-",u.id),nil,doc) or_return
    kai.note_set(t.store,LOGIN,{l.server,cached_name("",u.id),u.handle,u.name,device}) or_return
    machine_names(t,u.name,device,l.server,u.handle) or_return
    t.user_id=u.id
    sync.atomic_add(&t.generation,1)
    for team in a.teams {_=machine_team_refresh(t,l,team,l.server) or_return}
    for repo in a.repos {_=machine_repo_refresh(t,l,repo) or_return}
    return .None
}

machine_user :: proc(t:^Machine,allocator:=context.temp_allocator) -> (u:authority.User_Public,error:kai.Error) {
    _,doc:=kai.told_get(t.store,cached_name("user-",t.user_id),allocator) or_return
    x,e:=authority.user_public_of_bytes(doc,allocator)
    return x,e==.None && x.id==t.user_id?.None:.Corrupt
}

machine_repo :: proc(t:^Machine,id:kai.Repo_Id,allocator:=context.temp_allocator) -> (o:authority.Repo,error:kai.Error) {
    _,doc:=kai.told_get(t.store,cached_name("repo-",id),allocator) or_return
    x,e:=authority.repo_of_bytes(doc,allocator)
    return x,e==.None && x.id==id?.None:.Corrupt
}

machine_repo_refresh :: proc(t:^Machine,l:^Session,id:kai.Repo_Id) -> (o:authority.Repo,error:kai.Error) {
    x,doc,e:=repo_read(l,id)
    if e!=.None {return {},machine_said(t,l,e)}
    kai.told_set(t.store,cached_name("repo-",id),nil,doc) or_return
    machine_directory_refresh(t,l,{.Repo,([16]u8)(id)}) or_return
    sync.atomic_add(&t.generation,1)
    return x,.None
}

machine_team_create :: proc(t:^Machine,handle,name:string) -> (id:kai.Team_Id,error:kai.Error) {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    id=kai.random_id(kai.Team_Id)
    if e:=team_create(&l,id,handle,name);e!=.None {return {},machine_said(t,&l,e)}
    _,error=machine_team_refresh(t,&l,id,t.server)
    return
}

machine_repo_create :: proc(t:^Machine,name:string,owner:=authority.Owner{},visibility:=authority.Visibility.Private,access:=authority.Team_Access.Inherit) -> (id:kai.Repo_Id,error:kai.Error) {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    id=kai.random_id(kai.Repo_Id)
    x:=authority.Repo{id=id,owner=owner=={}?authority.user_owner(t.user_id):owner,name=name,visibility=visibility,team_access=access}
    if e:=repo_create(&l,x);e!=.None {return {},machine_said(t,&l,e)}
    _,error=machine_repo_refresh(t,&l,id)
    return
}

machine_invite_make :: proc(t:^Machine,scope:authority.Invite_Scope,role:kai.Role,seconds:u32=INVITE_SECONDS,max_uses:u16=1,label:="") -> (code:string,error:kai.Error) {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    code,error=invite_make(&l,scope,role,seconds,max_uses,label)
    if error!=.None {return "",machine_said(t,&l,error)}
    return code,machine_refresh(t,&l)
}

machine_invite_redeem :: proc(t:^Machine,server,code:string,handle:="",name:="",device:="") -> (x:Redemption,error:kai.Error) {
    l:Session
    machine_dial(t,server,&l) or_return
    defer session_close(&l)
    x,error=invite_redeem(&l,code,handle,name,device)
    if error!=.None {return {},machine_said(t,&l,error)}
    return x,machine_refresh(t,&l)
}

machine_invite_drop :: proc(t:^Machine,scope:authority.Invite_Scope,id:[16]u8) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=invite_drop(&l,scope,id);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_repo_transfer :: proc(t:^Machine,id:kai.Repo_Id,owner:authority.Owner) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=repo_transfer(&l,id,owner);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_repo_update :: proc(t:^Machine,x:authority.Repo) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=repo_update(&l,x);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_repo_delete :: proc(t:^Machine,id:kai.Repo_Id) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=repo_delete(&l,id);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_user_device_revoke :: proc(t:^Machine,key:kai.Key) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=user_device_revoke(&l,key);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_repo_member_set :: proc(t:^Machine,id:kai.Repo_Id,m:authority.Repo_Member) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=repo_member_set(&l,id,m);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_repo_member_remove :: proc(t:^Machine,id:kai.Repo_Id,user:kai.Principal_Id) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=repo_member_remove(&l,id,user);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_team_member_set :: proc(t:^Machine,id:kai.Team_Id,m:authority.Team_Member) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=team_member_set(&l,id,m);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

machine_team_member_remove :: proc(t:^Machine,id:kai.Team_Id,user:kai.Principal_Id) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    if e:=team_member_remove(&l,id,user);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}
