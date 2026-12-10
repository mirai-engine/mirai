package remote

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// The Kai state of one machine, in its store: its device key and how its
// person and the machine are named (kai/machine.odin), the orgs it is in with
// the server each lives on, what each server said last of the org and of its
// repositories (kai/told.odin), and the org repository each local repository
// is a workspace of. The server is the authority: what is kept here of it is
// a copy that lets the views, a pull of what an earlier one brought and a publish's
// checks work while the server is away, and every change of an org is asked
// of its server and read back. Each procedure that fails says in t.why what
// failed and how to fix it.

LINK_PREFIX :: "repo-" // + a local repository's hex: names the org (16 bytes) and repository (16 bytes) it is a workspace of
ORG_PREFIX :: "org-"   // + an org's hex: its server and its document, as last read
REFS_PREFIX :: "refs-" // + an org's hex, '-', a repository's hex: its refs document, as last read
INVITE_MARK :: "kai8"  // what an invite's text begins with
TOKEN_MARK :: "kait"   // and a token's
INVITE_SECONDS :: 72*3600

Team :: struct {
    store:^store.Store,
    identity:kai.Identity,
    name:string,       // of the person, "" until set
    device:string,     // of this machine
    why:string,        // what the last failure was and how to fix it, in the temp allocator
    generation:u64,    // atomic: moves whenever what a server said changes here
    cancel:^bool,      // set by another thread: ends the waits of the sessions the team opens with no cancel of their own
    allocator:runtime.Allocator,
}

// A repository of an org a local repository is a workspace of.
Link :: struct {local:kai.Repo_Id,org:kai.Org_Id,repo:kai.Repo_Id}

// Opens the Kai state of the machine whose store is s, making its key the
// first time.
team_open :: proc(t:^Team,s:^store.Store,allocator:=context.allocator) -> kai.Error {
    t^={store=s,allocator=allocator}
    identity,e:=kai.machine_identity(s)
    if e!=.None {return team_fail(t,e,"the device key at the root of the store does not read: give this user access to the store's folder")}
    t.identity=identity
    texts:=make([dynamic]string,context.temp_allocator)
    if kai.note_get(s,kai.PROFILE_NAME,&texts)==.None && len(texts)==2 {return team_names(t,texts[0],texts[1])}
    return .None
}

@(private)
team_names :: proc(t:^Team,name,device:string) -> kai.Error {
    n,ne:=strings.clone(name,t.allocator)
    d,de:=strings.clone(device,t.allocator)
    if ne!=nil || de!=nil {
        delete(n,t.allocator)
        delete(d,t.allocator)
        return .Out_Of_Memory
    }
    delete(t.name,t.allocator)
    delete(t.device,t.allocator)
    t.name,t.device=n,d
    return .None
}

team_close :: proc(t:^Team) {
    delete(t.name,t.allocator)
    delete(t.device,t.allocator)
    crypto.zero_explicit(&t.identity,size_of(kai.Identity))
    t^={}
}

@(private)
team_fail :: proc(t:^Team,e:kai.Error,why:string) -> kai.Error {
    t.why=why
    return e
}

// What a call of a session failed with, as the team says it.
team_said :: proc(t:^Team,l:^Session,e:kai.Error) -> kai.Error {
    if e!=.None {t.why=strings.clone(session_why(l,e),context.temp_allocator)}
    return e
}

// Names the person and this machine, which every org it makes or joins lists.
team_profile_set :: proc(t:^Team,name,device:string) -> kai.Error {
    if !kai.name_valid(name) || !kai.name_valid(device) {return team_fail(t,.Invalid_Argument,"a name has 1 to 64 bytes of UTF-8 without control characters: type your name and this machine's")}
    kai.note_set(t.store,kai.PROFILE_NAME,{name,device}) or_return
    return team_names(t,name,device)
}

@(private)
team_named :: proc(t:^Team) -> kai.Error {
    if t.name=="" || t.device=="" {return team_fail(t,.Invalid_Argument,"name yourself and this machine first: mirai kai org me <your name> <this machine>")}
    return .None
}

// --- Orgs ---

@(private)
org_name :: proc(org:kai.Org_Id) -> string {
    hex:[32]u8
    return strings.concatenate({ORG_PREFIX,kai.org_ref_name(org,&hex)},context.temp_allocator)
}

@(private)
refs_name :: proc(org:kai.Org_Id,repo:kai.Repo_Id) -> string {
    a,b:[32]u8
    r:=repo
    return strings.concatenate({REFS_PREFIX,kai.org_ref_name(org,&a),"-",kai.hex_text(r[:],b[:])},context.temp_allocator)
}

// The orgs this machine is in, in the temp allocator.
team_org_ids :: proc(t:^Team) -> []kai.Org_Id {
    out:=make([dynamic]kai.Org_Id,context.temp_allocator)
    refs,_:=store.ref_list(t.store,kai.SERVER_NAMESPACE,context.temp_allocator)
    for ref in refs {
        if !strings.has_prefix(ref.name,ORG_PREFIX) {continue}
        id:kai.Org_Id
        if kai.hex_parse(ref.name[len(ORG_PREFIX):],id[:]) {append(&out,id)}
    }
    return out[:]
}

// An org as its server said it last, and that server (host:port#key), in
// allocator: Missing when this machine is in no such org.
team_org :: proc(t:^Team,id:kai.Org_Id,allocator:=context.temp_allocator) -> (o:authority.Org,server:string,error:kai.Error) {
    _,doc,e:=kai.told_get(t.store,org_name(id),allocator)
    if e!=.None {return {},"",e}
    r:=kai.Reader{data=doc}
    server=kai.read_sized(&r)
    if r.short {return {},"",.Corrupt}
    ae:authority.Error
    if o,ae=authority.org_of_bytes(doc[r.at:],allocator);ae!=.None {return {},"",.Corrupt}
    return o,server,.None
}

// The role of this device in an org, or in the repository repo of it when
// it names one, as its server said it last.
team_role :: proc(t:^Team,id:kai.Org_Id,repo:=kai.Repo_Id{}) -> (role:kai.Role,member:bool) {
    o,_,e:=team_org(t,id)
    if e!=.None {return}
    role,member=authority.org_role(&o,t.identity.key)
    if repo!={} {role=authority.org_repo_role(&o,repo,t.identity.key)}
    return
}

@(private)
team_org_keep :: proc(t:^Team,id:kai.Org_Id,server:string,doc:[]u8) -> kai.Error {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,server)
    kai.write_bytes(&w,doc)
    if w.failed {return .Out_Of_Memory}
    kai.told_set(t.store,org_name(id),nil,w.data[:]) or_return
    sync.atomic_add(&t.generation,1)
    return .None
}

// Forgets an org on this machine: its server, what it said and the links of
// the workspaces that were of its repositories. The org and its repositories
// stay on the server.
team_org_forget :: proc(t:^Team,id:kai.Org_Id) -> kai.Error {
    refs,_:=store.ref_list(t.store,kai.SERVER_NAMESPACE,context.temp_allocator)
    hex:[32]u8
    prefix:=strings.concatenate({REFS_PREFIX,kai.org_ref_name(id,&hex),"-"},context.temp_allocator)
    for ref in refs {
        if strings.has_prefix(ref.name,prefix) {kai.told_remove(t.store,ref.name)}
    }
    for l in team_links(t) {
        if l.org==id {team_unlink(t,l.local)}
    }
    kai.told_remove(t.store,org_name(id)) or_return
    sync.atomic_add(&t.generation,1)
    return kai.store_error(store.commit(t.store))
}

// Opens a session to the server of an org this machine is in. within, when
// not zero, is how long a server that does not answer is waited for.
team_connect :: proc(t:^Team,org:kai.Org_Id,l:^Session,cancel:^bool=nil,within:time.Duration=0) -> kai.Error {
    _,server,e:=team_org(t,org)
    if e!=.None {return team_fail(t,e,"this machine is in no such org: mirai kai org lists its orgs")}
    return team_dial(t,server,l,cancel,within)
}

team_dial :: proc(t:^Team,server:string,l:^Session,cancel:^bool=nil,within:time.Duration=0) -> kai.Error {
    #partial switch e:=session_open(l,server,t.identity,cancel!=nil?cancel:t.cancel,t.allocator,within);e {
    case .None: return .None
    case .Invalid_Argument: return team_fail(t,e,"a server is named host:port#key, as mirai kai serve prints it")
    case .Unauthorized: return team_fail(t,e,fmt.tprintf("what answers at %s is not that server: check its name (host:port#key) with who runs it",server_host(server)))
    case .Version: return team_fail(t,e,fmt.tprintf("the server at %s runs another version of Kai than this machine: update Mirai on one of them, so both run the same",server_host(server)))
    case: return team_fail(t,.Unreachable,fmt.tprintf("the server at %s does not answer: check the network; what needs no server (commit, undo, a pull of what an earlier one brought) goes on",server_host(server)))
    }
}

// The host:port of a server's name.
server_host :: proc(server:string) -> string {
    if cut:=strings.index_byte(server,'#');cut>=0 {return server[:cut]}
    return server
}

// Reads an org from its server and keeps what it said.
team_org_refresh :: proc(t:^Team,l:^Session,org:kai.Org_Id,server:string) -> (o:authority.Org,error:kai.Error) {
    doc:[]u8
    o,doc,error=org_read(l,org)
    if error!=.None {return {},team_said(t,l,error)}
    team_org_keep(t,org,server,doc) or_return
    return o,.None
}

// Makes an org on server (host:port#key) with this device its first admin.
// operator: the secret of who runs the server; zero on a server open to anyone.
team_org_create :: proc(t:^Team,server,name:string,operator:[32]u8) -> (id:kai.Org_Id,error:kai.Error) {
    team_named(t) or_return
    if !kai.name_valid(name) {return {},team_fail(t,.Invalid_Argument,"an org's name has 1 to 64 bytes of UTF-8 without control characters")}
    l:Session
    team_dial(t,server,&l) or_return
    defer session_close(&l)
    id=kai.random_id(kai.Org_Id)
    if e:=org_create(&l,id,name,t.name,t.device,operator);e!=.None {return {},team_said(t,&l,e)}
    _,error=team_org_refresh(t,&l,id,server)
    return id,error
}

// The text of an invite: its server, its org and its secret, all a machine
// needs to join.
invite_text :: proc(server:string,org:kai.Org_Id,secret:[32]u8,mark:=INVITE_MARK) -> string {
    o,x:=org,secret
    bytes:=make([dynamic]u8,context.temp_allocator)
    append(&bytes,..o[:])
    append(&bytes,..x[:])
    append(&bytes,..transmute([]u8)server)
    return strings.concatenate({mark,kai.base32_encode(bytes[:])},context.temp_allocator)
}

// What invite_text wrote; ok false for a text that is none.
invite_parse :: proc(text:string,mark:=INVITE_MARK) -> (server:string,org:kai.Org_Id,secret:[32]u8,ok:bool) {
    trimmed:=strings.trim_space(text)
    if !strings.has_prefix(trimmed,mark) {return}
    bytes,decoded:=kai.base32_decode(trimmed[len(mark):])
    if !decoded || len(bytes)<=48 {return}
    copy(org[:],bytes[:16])
    copy(secret[:],bytes[16:48])
    server=string(bytes[48:])
    if _,_,valid:=kai.server_parse(server);!valid {return "",{},{},false}
    return server,org,secret,true
}

// Makes an invite of role to org for person, good for seconds: its text,
// which admits one device, once. An admin's.
team_invite :: proc(t:^Team,org:kai.Org_Id,role:kai.Role,person:string,seconds:u32=INVITE_SECONDS) -> (text:string,error:kai.Error) {
    _,server,e:=team_org(t,org)
    if e!=.None {return "",team_fail(t,e,"this machine is in no such org: mirai kai org lists its orgs")}
    l:Session
    team_dial(t,server,&l) or_return
    defer session_close(&l)
    secret,ie:=invite_make(&l,org,role,person,seconds)
    if ie!=.None {return "",team_said(t,&l,ie)}
    team_org_refresh(t,&l,org,server)
    return invite_text(server,org,secret),.None
}

// Joins the org of an invite's text: this device becomes the member the
// invite names, on the invite's server.
team_join :: proc(t:^Team,text:string) -> (org:kai.Org_Id,error:kai.Error) {
    team_named(t) or_return
    server,id,secret,ok:=invite_parse(text)
    if !ok {return {},team_fail(t,.Invalid_Argument,"that is no Kai invite: copy all of it, it begins with " + INVITE_MARK)}
    l:Session
    team_dial(t,server,&l) or_return
    defer session_close(&l)
    if _,e:=invite_redeem(&l,id,secret,t.name,t.device);e!=.None {
        if e==.Missing || e==.Expired {return {},team_fail(t,.Expired,"the invite is used or past its time: ask an admin of the org for a new one")}
        return {},team_said(t,&l,e)
    }
    _,error=team_org_refresh(t,&l,id,server)
    return id,error
}

// Asks the server of an org one change of it and keeps what the org is after.
@(private)
team_change :: proc(t:^Team,org:kai.Org_Id,data:rawptr,change:proc(l:^Session,org:kai.Org_Id,data:rawptr) -> kai.Error) -> kai.Error {
    _,server,e:=team_org(t,org)
    if e!=.None {return team_fail(t,e,"this machine is in no such org: mirai kai org lists its orgs")}
    l:Session
    team_dial(t,server,&l) or_return
    defer session_close(&l)
    if ce:=change(&l,org,data);ce!=.None {return team_said(t,&l,ce)}
    _,error:=team_org_refresh(t,&l,org,server)
    return error
}

// Adds a member to an org or changes its role and names: an admin's.
team_member_set :: proc(t:^Team,org:kai.Org_Id,member:authority.Member) -> kai.Error {
    m:=member
    return team_change(t,org,&m,proc(l:^Session,org:kai.Org_Id,data:rawptr) -> kai.Error {return member_set(l,org,(^authority.Member)(data)^)})
}

// Removes a member from an org: an admin's, or the member's own.
team_member_remove :: proc(t:^Team,org:kai.Org_Id,key:kai.Key) -> kai.Error {
    k:=key
    return team_change(t,org,&k,proc(l:^Session,org:kai.Org_Id,data:rawptr) -> kai.Error {return member_remove(l,org,(^kai.Key)(data)^)})
}

// Adds a repository to an org, or renames it or changes who reads it: a writer's.
team_repo_set :: proc(t:^Team,org:kai.Org_Id,repo:authority.Repo) -> kai.Error {
    r:=repo
    return team_change(t,org,&r,proc(l:^Session,org:kai.Org_Id,data:rawptr) -> kai.Error {return repo_set(l,org,(^authority.Repo)(data)^)})
}

// Takes a repository out of an org: an admin's, refused while a bookmark of
// another repository mounts it unless force.
team_repo_remove :: proc(t:^Team,org:kai.Org_Id,repo:kai.Repo_Id,force:=false) -> kai.Error {
    Removal :: struct {repo:kai.Repo_Id,force:bool}
    r:=Removal{repo,force}
    return team_change(t,org,&r,proc(l:^Session,org:kai.Org_Id,data:rawptr) -> kai.Error {
        x:=(^Removal)(data)^
        return repo_remove(l,org,x.repo,x.force)
    })
}

// --- Refs ---

// The bookmarks and device heads of a repository as its server said them
// last, in allocator: Missing when this machine never read them.
team_refs :: proc(t:^Team,org:kai.Org_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (refs:authority.Refs,error:kai.Error) {
    _,doc,e:=kai.told_get(t.store,refs_name(org,repo),allocator)
    if e!=.None {return {},e}
    ae:authority.Error
    if refs,ae=authority.refs_of_bytes(doc,allocator);ae!=.None {return {},.Corrupt}
    return refs,.None
}

// Where the bookmark name of a repository is, as its server said last.
team_bookmark :: proc(t:^Team,org:kai.Org_Id,repo:kai.Repo_Id,name:string) -> (target:kai.Revision,ok:bool) {
    refs,e:=team_refs(t,org,repo)
    if e!=.None {return}
    target=authority.refs_bookmark(&refs,name)
    return target,target!={}
}

// Reads the refs of a repository from its server, brings the history of what
// they name (every change and folder, no file) and keeps what it said: after
// it a log, a status against main and a pull's merge need no server.
team_refs_sync :: proc(t:^Team,l:^Session,org:kai.Org_Id,repo:kai.Repo_Id) -> (refs:authority.Refs,error:kai.Error) {
    doc:[]u8
    refs,doc,error=refs_read(l,org,repo)
    if error!=.None {return {},team_said(t,l,error)}
    have:=make([dynamic]kai.Revision,context.temp_allocator)
    if held,_,e:=kai.told_get(t.store,refs_name(org,repo));e==.None {
        for r in held {
            if store.chunk_has(t.store,r) {append(&have,r)}
        }
    }
    targets:=make([dynamic]kai.Revision,context.temp_allocator)
    for b in refs.bookmarks {append(&targets,b.target)}
    for h in refs.heads {append(&targets,h.target)}
    for target in targets {
        span:=kai.span_make()
        kai.span_skip(t.store,&span,have[:])
        kai.span_history(t.store,&span,{target})
        if len(span.missing)>0 {
            if e:=pull_graph(l,t.store,org,repo,target,have[:]);e!=.None {return {},team_said(t,l,e)}
        }
        append(&have,target)
    }
    kai.told_set(t.store,refs_name(org,repo),targets[:],doc) or_return
    sync.atomic_add(&t.generation,1)
    return refs,.None
}

// --- Links ---

// Makes the local repository a workspace of a repository of org.
team_link :: proc(t:^Team,l:Link) -> kai.Error {
    name:[len(LINK_PREFIX)+32]u8
    value:store.Hash
    org,repo:=l.org,l.repo
    copy(value[:16],org[:])
    copy(value[16:],repo[:])
    if e:=store.ref_set(t.store,kai.MACHINE_NAMESPACE,link_name(l.local,&name),value);e!=.None {return team_fail(t,kai.store_error(e),"the store refused the link: give this user access to the store")}
    return kai.store_error(store.commit(t.store))
}

// Ends the link of the local repository to a repository of an org, as its
// last workspace leaves this machine; nothing when it had none.
team_unlink :: proc(t:^Team,local:kai.Repo_Id) -> kai.Error {
    name:[len(LINK_PREFIX)+32]u8
    if e:=store.ref_remove(t.store,kai.MACHINE_NAMESPACE,link_name(local,&name));e!=.None && e!=.Missing {return team_fail(t,kai.store_error(e),"the store refused to drop the link: give this user access to the store")}
    return kai.store_error(store.commit(t.store))
}

// The repository of an org the local repository is a workspace of.
team_link_of :: proc(t:^Team,local:kai.Repo_Id) -> (l:Link,ok:bool) {
    name:[len(LINK_PREFIX)+32]u8
    value,e:=store.ref_get(t.store,kai.MACHINE_NAMESPACE,link_name(local,&name))
    if e!=.None {return}
    l.local=local
    copy(l.org[:],value[:16])
    copy(l.repo[:],value[16:])
    return l,true
}

// Every link of this machine, in the temp allocator.
team_links :: proc(t:^Team) -> []Link {
    out:=make([dynamic]Link,context.temp_allocator)
    refs,_:=store.ref_list(t.store,kai.MACHINE_NAMESPACE,context.temp_allocator)
    for ref in refs {
        if !strings.has_prefix(ref.name,LINK_PREFIX) {continue}
        l:Link
        if !kai.hex_parse(ref.name[len(LINK_PREFIX):],l.local[:]) {continue}
        value:=ref.hash
        copy(l.org[:],value[:16])
        copy(l.repo[:],value[16:])
        append(&out,l)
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
