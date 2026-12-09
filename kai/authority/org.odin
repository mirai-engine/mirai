package authority

import "base:runtime"
import "core:strings"
import "mirai:kai"

// An org as its server holds it: one document. A member is a device key with
// a role and the names of its person and its machine; the server is no
// member. An invite and a token are kept as the hash of
// their secret, so the document opens no door; both end with the member that
// made them.

Member :: struct {
    key:kai.Key,
    role:kai.Role,
    name:string,   // of the person
    device:string, // of the machine
}

Repo :: struct {
    id:kai.Repo_Id,
    public:bool, // its bookmarks and their history show to anyone
    name:string, // a folder's name on every system, one per org whatever its case
}

// One device, one time, until expires.
Invite :: struct {
    hash:[32]u8,   // secret_hash of its secret
    role:kai.Role,
    by:kai.Key,    // the admin that made it
    expires:i64,   // ns
    name:string,   // the person it admits; "" when whoever joins names itself
}

// What a token lets its bearer do with no device key: a build machine, or a
// tool that speaks to the cache through an adapter.
Scope :: enum u8 {
    Read,        // read every repository of the org
    Cache_Read,
    Cache_Write,
}
Scopes :: bit_set[Scope;u8]
SCOPES_ALL :: Scopes{.Read,.Cache_Read,.Cache_Write}

Token :: struct {
    hash:[32]u8,   // secret_hash of its secret
    scopes:Scopes,
    by:kai.Key,    // the admin that made it
    expires:i64,   // ns
    label:string,  // what it is for, as its maker says; "" when it says nothing
}

// What the allocator of the call that read it holds; freed with it.
Org :: struct {
    id:kai.Org_Id,
    name:string,
    members:[dynamic]Member, // sorted by key, each once, at least one admin
    repos:[dynamic]Repo,     // sorted by id, each once
    invites:[dynamic]Invite, // sorted by hash
    tokens:[dynamic]Token,   // sorted by hash
}

@(private)
id_of :: proc{member_id,repo_id,invite_id,token_id,head_id}
@(private)
member_id :: proc(m:^Member) -> kai.Key {return m.key}
@(private)
repo_id :: proc(r:^Repo) -> kai.Repo_Id {return r.id}
@(private)
invite_id :: proc(i:^Invite) -> [32]u8 {return i.hash}
@(private)
token_id :: proc(t:^Token) -> [32]u8 {return t.hash}

@(private)
role_valid :: proc(role:kai.Role) -> bool {
    return role<=max(kai.Role)
}

// The role of key in o; ok false when it is no member.
org_role :: proc(o:^Org,key:kai.Key) -> (role:kai.Role,ok:bool) {
    at,found:=place(o.members[:],key)
    if !found {return}
    return o.members[at].role,true
}

@(private)
admins :: proc(o:^Org) -> (count:int) {
    for m in o.members {
        if m.role==.Admin {count+=1}
    }
    return
}

@(private)
is_admin :: proc(o:^Org,key:kai.Key) -> bool {
    role,ok:=org_role(o,key)
    return ok && role==.Admin
}

// A new org whose one member is admin, as an admin.
org_make :: proc(id:kai.Org_Id,name:string,admin:Member,allocator:runtime.Allocator) -> (o:Org,error:Error) {
    if id=={} || admin.key=={} || !kai.name_valid(name) || !kai.name_valid(admin.name) || !kai.name_valid(admin.device) {return {},.Invalid_Argument}
    o={id=id,name=name}
    o.members=make([dynamic]Member,allocator)
    o.repos=make([dynamic]Repo,allocator)
    o.invites=make([dynamic]Invite,allocator)
    o.tokens=make([dynamic]Token,allocator)
    first:=admin
    first.role=.Admin
    insert(&o.members,0,first,MEMBERS_MAX) or_return
    return o,.None
}

// Adds member, or changes its role and names: an admin's.
org_member_set :: proc(o:^Org,actor:kai.Key,member:Member) -> Error {
    if !is_admin(o,actor) {return .Unauthorized}
    if member.key=={} || !role_valid(member.role) || !kai.name_valid(member.name) || !kai.name_valid(member.device) {return .Invalid_Argument}
    at,found:=place(o.members[:],member.key)
    if !found {return insert(&o.members,at,member,MEMBERS_MAX)}
    if o.members[at].role==.Admin && member.role!=.Admin && admins(o)==1 {return .Last_Admin}
    o.members[at]=member
    return .None
}

// Removes the member key, with the invites and the tokens it made: an
// admin's, or key's own leaving.
org_member_remove :: proc(o:^Org,actor:kai.Key,key:kai.Key) -> Error {
    if actor!=key && !is_admin(o,actor) {return .Unauthorized}
    at,found:=place(o.members[:],key)
    if !found {return actor==key?.Unauthorized:.Missing}
    if o.members[at].role==.Admin && admins(o)==1 {return .Last_Admin}
    ordered_remove(&o.members,at)
    #reverse for invite,i in o.invites {
        if invite.by==key {ordered_remove(&o.invites,i)}
    }
    #reverse for token,i in o.tokens {
        if token.by==key {ordered_remove(&o.tokens,i)}
    }
    return .None
}

// Adds a repository, a writer's; or renames one or changes whether it is
// public, an admin's. No two of an org share a name, whatever its case: a
// pull puts each in a folder of its name.
org_repo_set :: proc(o:^Org,actor:kai.Key,repo:Repo) -> Error {
    role,member:=org_role(o,actor)
    if !member || role<.Writer {return .Unauthorized}
    if repo.id=={} || !kai.repo_name_valid(repo.name) {return .Invalid_Argument}
    at,found:=place(o.repos[:],repo.id)
    if found && o.repos[at]==repo {return .None}
    if found && role!=.Admin {return .Unauthorized}
    for other,i in o.repos {
        if !(found && i==at) && strings.equal_fold(other.name,repo.name) {return .Exists}
    }
    if !found {return insert(&o.repos,at,repo,REPOS_MAX)}
    o.repos[at]=repo
    return .None
}

// Takes a repository out of the org: an admin's. Its bookmarks and locks stay
// in their documents until the server's retention drops them.
org_repo_remove :: proc(o:^Org,actor:kai.Key,repo:kai.Repo_Id) -> Error {
    if !is_admin(o,actor) {return .Unauthorized}
    at,found:=place(o.repos[:],repo)
    if !found {return .Missing}
    ordered_remove(&o.repos,at)
    return .None
}

// Whether the org lists repo.
org_repo :: proc(o:^Org,repo:kai.Repo_Id) -> (listed:Repo,ok:bool) {
    at,found:=place(o.repos[:],repo)
    if !found {return}
    return o.repos[at],true
}

@(private)
time_valid :: proc(expires,now:i64,seconds_max:i64) -> bool {
    return expires>now && expires-now<=seconds_max*1e9
}

// Keeps an invite, an admin's (invite.by is set to it); those past their time
// go on the way.
org_invite_add :: proc(o:^Org,actor:kai.Key,invite:Invite,now:i64) -> Error {
    if !is_admin(o,actor) {return .Unauthorized}
    if !role_valid(invite.role) || invite.name!="" && !kai.name_valid(invite.name) || !time_valid(invite.expires,now,INVITE_SECONDS_MAX) {return .Invalid_Argument}
    #reverse for held,i in o.invites {
        if held.expires<=now {ordered_remove(&o.invites,i)}
    }
    at,found:=place(o.invites[:],invite.hash)
    if found {return .Exists}
    made:=invite
    made.by=actor
    return insert(&o.invites,at,made,INVITES_MAX)
}

// Takes an invite back before it is used: an admin's.
org_invite_drop :: proc(o:^Org,actor:kai.Key,hash:[32]u8) -> Error {
    if !is_admin(o,actor) {return .Unauthorized}
    at,found:=place(o.invites[:],hash)
    if !found {return .Missing}
    ordered_remove(&o.invites,at)
    return .None
}

// Admits the device member.key by the invite of secret, which goes with it:
// one invite, one device. The invite gives the role, and the person's name
// when it names one.
org_invite_redeem :: proc(o:^Org,secret:[32]u8,member:Member,now:i64) -> (role:kai.Role,error:Error) {
    if member.key=={} || !kai.name_valid(member.name) || !kai.name_valid(member.device) {return {},.Invalid_Argument}
    at,found:=place(o.invites[:],secret_hash(secret))
    if !found {return {},.Missing}
    invite:=o.invites[at]
    if invite.expires<=now {return {},.Expired}
    to,listed:=place(o.members[:],member.key)
    if listed {return {},.Exists}
    admitted:=member
    admitted.role=invite.role
    if invite.name!="" {admitted.name=invite.name}
    insert(&o.members,to,admitted,MEMBERS_MAX) or_return
    ordered_remove(&o.invites,at)
    return invite.role,.None
}

// Keeps a token, an admin's (token.by is set to it); those past their time go
// on the way.
org_token_add :: proc(o:^Org,actor:kai.Key,token:Token,now:i64) -> Error {
    if !is_admin(o,actor) {return .Unauthorized}
    if token.scopes=={} || token.scopes-SCOPES_ALL!={} || token.label!="" && !kai.name_valid(token.label) || !time_valid(token.expires,now,TOKEN_SECONDS_MAX) {return .Invalid_Argument}
    #reverse for held,i in o.tokens {
        if held.expires<=now {ordered_remove(&o.tokens,i)}
    }
    at,found:=place(o.tokens[:],token.hash)
    if found {return .Exists}
    made:=token
    made.by=actor
    return insert(&o.tokens,at,made,TOKENS_MAX)
}

// Ends a token: an admin's.
org_token_drop :: proc(o:^Org,actor:kai.Key,hash:[32]u8) -> Error {
    if !is_admin(o,actor) {return .Unauthorized}
    at,found:=place(o.tokens[:],hash)
    if !found {return .Missing}
    ordered_remove(&o.tokens,at)
    return .None
}

// Whether the token of secret gives scope now.
org_token_allows :: proc(o:^Org,secret:[32]u8,scope:Scope,now:i64) -> bool {
    at,found:=place(o.tokens[:],secret_hash(secret))
    return found && o.tokens[at].expires>now && scope in o.tokens[at].scopes
}

@(private)
org_encode :: proc(o:^Org,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Org,allocator)
    kai.write_value(&w,o.id)
    kai.write_value(&w,u16le(len(o.members)))
    kai.write_value(&w,u16le(len(o.repos)))
    kai.write_value(&w,u16le(len(o.invites)))
    kai.write_value(&w,u16le(len(o.tokens)))
    kai.write_sized(&w,o.name)
    for m in o.members {
        kai.write_value(&w,m.key)
        kai.write_value(&w,m.role)
        kai.write_sized(&w,m.name)
        kai.write_sized(&w,m.device)
    }
    for r in o.repos {
        kai.write_value(&w,r.id)
        kai.write_value(&w,u8(r.public))
        kai.write_sized(&w,r.name)
    }
    for i in o.invites {
        kai.write_value(&w,i.hash)
        kai.write_value(&w,i.role)
        kai.write_value(&w,i.by)
        kai.write_value(&w,i64le(i.expires))
        kai.write_sized(&w,i.name)
    }
    for t in o.tokens {
        kai.write_value(&w,t.hash)
        kai.write_value(&w,transmute(u8)t.scopes)
        kai.write_value(&w,t.by)
        kai.write_value(&w,i64le(t.expires))
        kai.write_sized(&w,t.label)
    }
    return
}

// The org of a document's body, whose texts stay in body.
@(private)
org_decode :: proc(body:[]u8,allocator:runtime.Allocator) -> (o:Org,error:Error) {
    r:=kai.Reader{data=body}
    o.id=kai.read_value(&r,kai.Org_Id)
    members:=int(kai.read_value(&r,u16le))
    repos:=int(kai.read_value(&r,u16le))
    invites:=int(kai.read_value(&r,u16le))
    tokens:=int(kai.read_value(&r,u16le))
    o.name=kai.read_sized(&r)
    if r.short || o.id=={} || members>MEMBERS_MAX || repos>REPOS_MAX || invites>INVITES_MAX || tokens>TOKENS_MAX || !kai.name_valid(o.name) {return {},.Corrupt}
    o.members=make([dynamic]Member,allocator)
    o.repos=make([dynamic]Repo,allocator)
    o.invites=make([dynamic]Invite,allocator)
    o.tokens=make([dynamic]Token,allocator)
    for _ in 0..<members {
        m:=Member{key=kai.read_value(&r,kai.Key),role=kai.read_value(&r,kai.Role),name=kai.read_sized(&r),device=kai.read_sized(&r)}
        at,found:=place(o.members[:],m.key)
        if r.short || found || at!=len(o.members) || m.key=={} || !role_valid(m.role) || !kai.name_valid(m.name) || !kai.name_valid(m.device) {return {},.Corrupt}
        if _,e:=append(&o.members,m);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<repos {
        id:=kai.read_value(&r,kai.Repo_Id)
        public:=kai.read_value(&r,u8)
        repo:=Repo{id=id,public=public==1,name=kai.read_sized(&r)}
        at,found:=place(o.repos[:],repo.id)
        if r.short || found || at!=len(o.repos) || id=={} || public>1 || !kai.repo_name_valid(repo.name) {return {},.Corrupt}
        if _,e:=append(&o.repos,repo);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<invites {
        i:=Invite{hash=kai.read_value(&r,[32]u8),role=kai.read_value(&r,kai.Role),by=kai.read_value(&r,kai.Key),expires=i64(kai.read_value(&r,i64le)),name=kai.read_sized(&r)}
        at,found:=place(o.invites[:],i.hash)
        if r.short || found || at!=len(o.invites) || !role_valid(i.role) || i.name!="" && !kai.name_valid(i.name) {return {},.Corrupt}
        if _,e:=append(&o.invites,i);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<tokens {
        t:=Token{hash=kai.read_value(&r,[32]u8),scopes=transmute(Scopes)kai.read_value(&r,u8),by=kai.read_value(&r,kai.Key),expires=i64(kai.read_value(&r,i64le)),label=kai.read_sized(&r)}
        at,found:=place(o.tokens[:],t.hash)
        if r.short || found || at!=len(o.tokens) || t.scopes=={} || t.scopes-SCOPES_ALL!={} || t.label!="" && !kai.name_valid(t.label) {return {},.Corrupt}
        if _,e:=append(&o.tokens,t);e!=nil {return {},.Out_Of_Memory}
    }
    if r.short || r.at!=len(r.data) {return {},.Corrupt}
    return o,.None
}

@(private)
org_load :: proc(b:Backing,org:kai.Org_Id,allocator:runtime.Allocator) -> (o:Org,version:Version,error:Error) {
    body:[]u8
    name:[DOC_NAME]u8
    body,version=load(b,org_doc(org,name[:]),.Org,allocator) or_return
    o=org_decode(body,allocator) or_return
    // What a server shows of an org may list no member; what it keeps has an admin.
    if o.id!=org || admins(&o)==0 {return {},{},.Corrupt}
    return
}

@(private)
org_save :: proc(b:Backing,o:^Org,expect:Version,allocator:runtime.Allocator) -> Error {
    w:=org_encode(o,allocator)
    name:[DOC_NAME]u8
    return save(b,org_doc(o.id,name[:]),&w,expect)
}

// --- What a server calls: each reads the org, changes it and writes it back
// while nobody else wrote it, in allocator, which the caller frees at once.

// The org as the server holds it now.
org_read :: proc(b:Backing,org:kai.Org_Id,allocator:=context.temp_allocator) -> (o:Org,error:Error) {
    o,_=org_load(b,org,allocator) or_return
    return
}

// Makes the org id with admin its one member; Exists when the server has it.
org_create :: proc(b:Backing,id:kai.Org_Id,name:string,admin:Member,allocator:=context.temp_allocator) -> Error {
    o:=org_make(id,name,admin,allocator) or_return
    e:=org_save(b,&o,{},allocator)
    return e==.Conflict?.Exists:e
}

member_set :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,member:Member,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_member_set(&o,actor,member) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

member_remove :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,key:kai.Key,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_member_remove(&o,actor,key) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

repo_set :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,repo:Repo,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_repo_set(&o,actor,repo) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

repo_remove :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_repo_remove(&o,actor,repo) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

// Keeps an invite of secret, which the caller drew and hands to the admin:
// for role, for seconds from now, naming the person when name is not "".
invite_make :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,secret:[32]u8,role:kai.Role,name:string,now:i64,seconds:i64,allocator:=context.temp_allocator) -> Error {
    if seconds<=0 || seconds>INVITE_SECONDS_MAX {return .Invalid_Argument}
    invite:=Invite{hash=secret_hash(secret),role=role,expires=now+seconds*1e9,name=name}
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_invite_add(&o,actor,invite,now) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

invite_drop :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,hash:[32]u8,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_invite_drop(&o,actor,hash) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

// Admits member.key by the invite of secret. Of two devices that redeem one
// invite at once, the write of one holds and the other finds it gone.
invite_redeem :: proc(b:Backing,org:kai.Org_Id,secret:[32]u8,member:Member,now:i64,allocator:=context.temp_allocator) -> (role:kai.Role,error:Error) {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        role=org_invite_redeem(&o,secret,member,now) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return role,e}
    }
    return {},.Busy
}

// Keeps a token of secret, which the caller drew and hands to the admin.
token_make :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,secret:[32]u8,scopes:Scopes,label:string,now:i64,seconds:i64,allocator:=context.temp_allocator) -> Error {
    if seconds<=0 || seconds>TOKEN_SECONDS_MAX {return .Invalid_Argument}
    token:=Token{hash=secret_hash(secret),scopes=scopes,expires=now+seconds*1e9,label=label}
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_token_add(&o,actor,token,now) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

token_drop :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,hash:[32]u8,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_token_drop(&o,actor,hash) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

// Whether the token of secret gives scope in org now.
token_allows :: proc(b:Backing,org:kai.Org_Id,secret:[32]u8,scope:Scope,now:i64,allocator:=context.temp_allocator) -> bool {
    o,_,e:=org_load(b,org,allocator)
    return e==.None && org_token_allows(&o,secret,scope,now)
}
