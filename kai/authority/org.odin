package authority

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "mirai:kai"

// An org as its server holds it: one document. A member is a device key with
// a role and the names of its person and its machine; the server is no
// member. A member's role in the org is its role in each repository, unless
// the repository says otherwise (org_repo_role): a member of role None reads
// only the repositories that list it. An invite and a token are kept as the
// hash of their secret, so the document opens no door; both end with the
// member that made them.

Member :: struct {
    key:kai.Key,
    role:kai.Role,
    name:string,   // of the person
    device:string, // of the machine
}

// A device that left the org, and when.
Departed :: struct {
    key:kai.Key,
    left_at:i64, // ns
}

// Who a repository is for, beside the members it lists with a role.
Repo_Access :: enum u8 {
    Org,    // the org's members, each by its role in the org
    Public, // those, and its bookmarks and their history show to anyone
    Listed, // the members it lists alone, and those of its min_role when it has one
}

// The role of one member in one repository, whatever its role in the org.
Repo_Role :: struct {
    key:kai.Key,
    role:kai.Role,
}

Repo :: struct {
    id:kai.Repo_Id,
    access:Repo_Access,
    min_role:kai.Role,        // the least role in the org that gives a member its role here; None: any but None
    owner_repo:kai.Repo_Id,   // the repository this one keeps a private part of; zero: it stands alone
    name:string,              // a folder's name on every system, one per org whatever its case
    roles:[dynamic]Repo_Role, // sorted by key, each once, members all
}

// Who writes the org's cache of derived data.
Cache_Policy :: enum u8 {
    Writers,     // the org's writers, and the tokens that say so
    Tokens_Only, // those tokens alone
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
    cache_policy:Cache_Policy,
    maker:kai.Key,           // the device that made it on an open server without the operator's secret; zero: made with it
    members:[dynamic]Member, // sorted by key, each once, at least one admin
    departed:[dynamic]Departed, // sorted by key, each once, no member among them
    repos:[dynamic]Repo,     // sorted by id, each once
    invites:[dynamic]Invite, // sorted by hash
    tokens:[dynamic]Token,   // sorted by hash
}

@(private)
id_of :: proc{member_id,departed_id,repo_id,repo_role_key,invite_id,token_id,head_id,key_id,obliterated_id,upload_id}
@(private)
member_id :: proc(m:^Member) -> kai.Key {return m.key}
@(private)
departed_id :: proc(d:^Departed) -> kai.Key {return d.key}
@(private)
repo_role_key :: proc(r:^Repo_Role) -> kai.Key {return r.key}
@(private)
key_id :: proc(k:^kai.Key) -> kai.Key {return k^}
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

// The role key has in the repository repo of o, which is what it may do
// there: Reader reads it, Writer moves its refs and holds its files, Admin
// takes them over. An admin of the org is one of each repository; a member the
// repository lists has the role it lists; another member has its role in the
// org when that is not None, reaches the repository's min_role and the
// repository is not for those it lists alone; and anyone reads a public one.
// None when nothing gives key a role: a device that is no member, a member of
// role None, a repository the org does not list.
org_repo_role :: proc(o:^Org,repo:kai.Repo_Id,key:kai.Key) -> kai.Role {
    listed,ok:=org_repo(o,repo)
    if !ok {return .None}
    return max(repo_own_role(o,&listed,key),listed.access==.Public?kai.Role.Reader:kai.Role.None)
}

// The role the org and the repository give key there, leaving out what a
// public one gives anyone.
@(private)
repo_own_role :: proc(o:^Org,listed:^Repo,key:kai.Key) -> kai.Role {
    role,member:=org_role(o,key)
    switch {
    case !member: return .None
    case role==.Admin: return .Admin
    }
    if at,found:=place(listed.roles[:],key);found {return listed.roles[at].role}
    if role<listed.min_role || listed.access==.Listed && listed.min_role==.None {return .None}
    return role
}

// Whether key works in the repository repo of o: it has a role there of its
// own. Those meet one another and know one another's names; who reads a
// public repository as anyone does meets nobody.
org_repo_peer :: proc(o:^Org,repo:kai.Repo_Id,key:kai.Key) -> bool {
    listed,ok:=org_repo(o,repo)
    return ok && repo_own_role(o,&listed,key)>=.Reader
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
    o.departed=make([dynamic]Departed,allocator)
    o.repos=make([dynamic]Repo,allocator)
    o.invites=make([dynamic]Invite,allocator)
    o.tokens=make([dynamic]Token,allocator)
    first:=admin
    first.role=.Admin
    insert(&o.members,0,first,MEMBERS_MAX) or_return
    return o,.None
}

// Lists member at its place among the members: a key that left and comes
// back is no longer among who left.
@(private)
member_admit :: proc(o:^Org,at:int,member:Member) -> Error {
    insert(&o.members,at,member,MEMBERS_MAX) or_return
    if left,departed:=place(o.departed[:],member.key);departed {ordered_remove(&o.departed,left)}
    return .None
}

// Adds member, or changes its role and names: an admin's.
org_member_set :: proc(o:^Org,actor:kai.Key,member:Member) -> Error {
    if !is_admin(o,actor) {return .Unauthorized}
    if member.key=={} || !role_valid(member.role) || !kai.name_valid(member.name) || !kai.name_valid(member.device) {return .Invalid_Argument}
    at,found:=place(o.members[:],member.key)
    if !found {return member_admit(o,at,member)}
    if o.members[at].role==.Admin && member.role!=.Admin && admins(o)==1 {return .Last_Admin}
    o.members[at]=member
    return .None
}

// A device that is a member again is none that left.
@(private)
departed_forget :: proc(o:^Org,key:kai.Key) {
    if at,found:=place(o.departed[:],key);found {ordered_remove(&o.departed,at)}
}

// Removes the member key, with the invites and the tokens it made and the
// roles repositories list for it: an admin's, or key's own leaving. The org
// records that it left at now (ns), so what its heads reach is kept for a
// time (heads_retire); with as many recorded as it keeps, the one that left
// longest ago goes.
org_member_remove :: proc(o:^Org,actor:kai.Key,key:kai.Key,now:i64) -> Error {
    if actor!=key && !is_admin(o,actor) {return .Unauthorized}
    at,found:=place(o.members[:],key)
    if !found {return actor==key?.Unauthorized:.Missing}
    if o.members[at].role==.Admin && admins(o)==1 {return .Last_Admin}
    ordered_remove(&o.members,at)
    if len(o.departed)>=DEPARTED_MAX {
        oldest:=0
        for d,i in o.departed {
            if d.left_at<o.departed[oldest].left_at {oldest=i}
        }
        ordered_remove(&o.departed,oldest)
    }
    to,_:=place(o.departed[:],key)
    insert(&o.departed,to,Departed{key,now},DEPARTED_MAX) or_return
    #reverse for invite,i in o.invites {
        if invite.by==key {ordered_remove(&o.invites,i)}
    }
    #reverse for token,i in o.tokens {
        if token.by==key {ordered_remove(&o.tokens,i)}
    }
    for &repo in o.repos {
        if listed,held:=place(repo.roles[:],key);held {ordered_remove(&repo.roles,listed)}
    }
    return .None
}

// Whether a repository is one an org may list: its id, name, access and
// min_role in their ranges, not its own owner, and the roles it lists sorted
// by key, each of a member of o, once.
@(private)
repo_valid :: proc(o:^Org,repo:^Repo) -> bool {
    if repo.id=={} || !kai.repo_name_valid(repo.name) || repo.access>max(Repo_Access) || !role_valid(repo.min_role) || repo.owner_repo==repo.id || len(repo.roles)>REPO_ROLES_MAX {return false}
    for x,i in repo.roles {
        if x.key=={} || !role_valid(x.role) || i>0 && mem.compare(mem.ptr_to_bytes(&repo.roles[i-1].key),mem.ptr_to_bytes(&repo.roles[i].key))>=0 {return false}
        if _,member:=org_role(o,x.key);!member {return false}
    }
    return true
}

@(private)
repo_same :: proc(a,b:^Repo) -> bool {
    return a.id==b.id && a.access==b.access && a.min_role==b.min_role && a.owner_repo==b.owner_repo && a.name==b.name && slice.equal(a.roles[:],b.roles[:])
}

// Adds a repository, a writer's; or renames one or changes who it is for, an
// admin's; changed false when it is listed so already. No two of an org share
// a name, whatever its case: a pull puts each in a folder of its name.
org_repo_set :: proc(o:^Org,actor:kai.Key,repo:Repo) -> (changed:bool,error:Error) {
    repo:=repo
    role,member:=org_role(o,actor)
    if !member || role<.Writer {return false,.Unauthorized}
    if !repo_valid(o,&repo) {return false,.Invalid_Argument}
    // An owner is a repository of the org that stands alone, and owns no repository that owns another.
    if repo.owner_repo!={} {
        owner,listed:=org_repo(o,repo.owner_repo)
        if !listed || owner.owner_repo!={} {return false,.Invalid_Argument}
    }
    at,found:=place(o.repos[:],repo.id)
    if found && repo_same(&o.repos[at],&repo) {return false,.None}
    if found && role!=.Admin {return false,.Unauthorized}
    for other,i in o.repos {
        if !(found && i==at) && strings.equal_fold(other.name,repo.name) {return false,.Exists}
    }
    if !found {return true,insert(&o.repos,at,repo,REPOS_MAX)}
    o.repos[at]=repo
    return true,.None
}

// Takes a repository out of the org: an admin's.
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
    member_admit(o,to,admitted) or_return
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
    kai.write_value(&w,o.cache_policy)
    kai.write_value(&w,o.maker)
    kai.write_value(&w,u16le(len(o.members)))
    kai.write_value(&w,u16le(len(o.departed)))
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
    for d in o.departed {
        kai.write_value(&w,d.key)
        kai.write_value(&w,i64le(d.left_at))
    }
    for r in o.repos {
        kai.write_value(&w,r.id)
        kai.write_value(&w,r.access)
        kai.write_value(&w,r.min_role)
        kai.write_value(&w,r.owner_repo)
        kai.write_value(&w,u16le(len(r.roles)))
        kai.write_sized(&w,r.name)
        for x in r.roles {
            kai.write_value(&w,x.key)
            kai.write_value(&w,x.role)
        }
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
    o.cache_policy=kai.read_value(&r,Cache_Policy)
    o.maker=kai.read_value(&r,kai.Key)
    members:=int(kai.read_value(&r,u16le))
    departed:=int(kai.read_value(&r,u16le))
    repos:=int(kai.read_value(&r,u16le))
    invites:=int(kai.read_value(&r,u16le))
    tokens:=int(kai.read_value(&r,u16le))
    o.name=kai.read_sized(&r)
    if r.short || o.id=={} || o.cache_policy>max(Cache_Policy) || members>MEMBERS_MAX || departed>DEPARTED_MAX || repos>REPOS_MAX || invites>INVITES_MAX || tokens>TOKENS_MAX || !kai.name_valid(o.name) {return {},.Corrupt}
    o.members=make([dynamic]Member,allocator)
    o.departed=make([dynamic]Departed,allocator)
    o.repos=make([dynamic]Repo,allocator)
    o.invites=make([dynamic]Invite,allocator)
    o.tokens=make([dynamic]Token,allocator)
    for _ in 0..<members {
        m:=Member{key=kai.read_value(&r,kai.Key),role=kai.read_value(&r,kai.Role),name=kai.read_sized(&r),device=kai.read_sized(&r)}
        at,found:=place(o.members[:],m.key)
        if r.short || found || at!=len(o.members) || m.key=={} || !role_valid(m.role) || !kai.name_valid(m.name) || !kai.name_valid(m.device) {return {},.Corrupt}
        if _,e:=append(&o.members,m);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<departed {
        d:=Departed{key=kai.read_value(&r,kai.Key),left_at=i64(kai.read_value(&r,i64le))}
        at,found:=place(o.departed[:],d.key)
        _,member:=org_role(&o,d.key)
        if r.short || found || at!=len(o.departed) || d.key=={} || member {return {},.Corrupt}
        if _,e:=append(&o.departed,d);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<repos {
        repo:=Repo{id=kai.read_value(&r,kai.Repo_Id),access=kai.read_value(&r,Repo_Access),min_role=kai.read_value(&r,kai.Role),owner_repo=kai.read_value(&r,kai.Repo_Id)}
        roles:=int(kai.read_value(&r,u16le))
        repo.name=kai.read_sized(&r)
        if r.short || roles>REPO_ROLES_MAX {return {},.Corrupt}
        repo.roles=make([dynamic]Repo_Role,allocator)
        for _ in 0..<roles {
            own:=Repo_Role{key=kai.read_value(&r,kai.Key),role=kai.read_value(&r,kai.Role)}
            if r.short {return {},.Corrupt}
            if _,e:=append(&repo.roles,own);e!=nil {return {},.Out_Of_Memory}
        }
        at,found:=place(o.repos[:],repo.id)
        if r.short || found || at!=len(o.repos) || !repo_valid(&o,&repo) {return {},.Corrupt}
        for other in o.repos {
            if strings.equal_fold(other.name,repo.name) {return {},.Corrupt}
        }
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

// --- What a server calls: each reads the org, changes it, writes it back
// while nobody else wrote it and adds its line to the org's log (audit.odin),
// in allocator, which the caller frees at once.

// The org as the server holds it now.
org_read :: proc(b:Backing,org:kai.Org_Id,allocator:=context.temp_allocator) -> (o:Org,error:Error) {
    o,_=org_load(b,org,allocator) or_return
    return
}

// Makes the org id with admin its one member; Exists when the server has it.
// free: an open server made it without the operator's secret, so admin is its
// maker.
org_create :: proc(b:Backing,id:kai.Org_Id,name:string,admin:Member,now:i64,free:=false,allocator:=context.temp_allocator) -> Error {
    o:=org_make(id,name,admin,allocator) or_return
    if free {o.maker=admin.key}
    e:=org_save(b,&o,{},allocator)
    return logged(e==.Conflict?.Exists:e,b,id,{},admin.key,now,allocator,"made the org %s",name)
}

member_set :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,member:Member,now:i64,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_member_set(&o,actor,member) or_return
        key,roles:=member.key,ROLE_WORDS
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,{},actor,now,allocator,"member %s@%s (%s) is %s",member.name,member.device,short(key[:]),roles[member.role])}
    }
    return .Busy
}

member_remove :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,key:kai.Key,now:i64,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_member_remove(&o,actor,key,now) or_return
        gone:=key
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,{},actor,now,allocator,"member %s is out of the org",short(gone[:]))}
    }
    return .Busy
}

repo_set :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,repo:Repo,now:i64,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        was,_:=org_repo(&o,repo.id)
        changed:=org_repo_set(&o,actor,repo) or_return
        if !changed {return .None}
        access,roles:=ACCESS_WORDS,ROLE_WORDS
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,repo.id,actor,now,allocator,"repository %s is for %s, least role %s%s",repo.name,access[repo.access],roles[repo.min_role],roles_changed(&o,was.roles[:],repo.roles[:],allocator))}
    }
    return .Busy
}

// Takes a repository out of the org. Its documents stay until repo_forget.
repo_remove :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,repo:kai.Repo_Id,now:i64,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_repo_remove(&o,actor,repo) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,repo,actor,now,allocator,"repository removed from the org")}
    }
    return .Busy
}

// Removes the documents of a repository the org no longer lists, so one of
// its id listed again begins with no bookmark, head or hold. Exists while the
// org lists it. The caller lets nothing else write them meanwhile.
repo_forget :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> Error {
    o,_:=org_load(b,org,allocator) or_return
    if _,listed:=org_repo(&o,repo);listed {return .Exists}
    for kind in REPO_DOCS {
        name:[DOC_NAME]u8
        doc:=repo_doc(kind,org,repo,name[:])
        removed:=false
        for _ in 0..<UPDATE_TRIES {
            _,version,e:=b.get(b.data,doc,allocator)
            if e==.None {_,e=b.put(b.data,doc,nil,version)}
            if e==.Conflict {continue}
            if e!=.Missing && e!=.None {return e}
            removed=true
            break
        }
        if !removed {return .Busy}
    }
    return .None
}

// Keeps an invite of secret, which the caller drew and hands to the admin:
// for role, for seconds from now, naming the person when name is not "".
invite_make :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,secret:[32]u8,role:kai.Role,name:string,now:i64,seconds:i64,allocator:=context.temp_allocator) -> Error {
    if seconds<=0 || seconds>INVITE_SECONDS_MAX {return .Invalid_Argument}
    invite:=Invite{hash=secret_hash(secret),role=role,expires=now+seconds*1e9,name=name}
    roles:=ROLE_WORDS
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_invite_add(&o,actor,invite,now) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,{},actor,now,allocator,"invite %s made: %s for %s",short(invite.hash[:]),roles[role],name!=""?name:"whoever joins")}
    }
    return .Busy
}

invite_drop :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,hash:[32]u8,now:i64,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_invite_drop(&o,actor,hash) or_return
        dropped:=hash
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,{},actor,now,allocator,"invite %s dropped",short(dropped[:]))}
    }
    return .Busy
}

// Admits member.key by the invite of secret. Of two devices that redeem one
// invite at once, the write of one holds and the other finds it gone.
invite_redeem :: proc(b:Backing,org:kai.Org_Id,secret:[32]u8,member:Member,now:i64,allocator:=context.temp_allocator) -> (role:kai.Role,error:Error) {
    used,roles:=secret_hash(secret),ROLE_WORDS
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        role=org_invite_redeem(&o,secret,member,now) or_return
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return role,logged(e,b,org,{},member.key,now,allocator,"invite %s admitted %s@%s as %s",short(used[:]),member.name,member.device,roles[role])}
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
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,{},actor,now,allocator,"token %s made: %s, for %d days",short(token.hash[:]),label!=""?label:"no label",seconds/(24*3600))}
    }
    return .Busy
}

token_drop :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,hash:[32]u8,now:i64,allocator:=context.temp_allocator) -> Error {
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        org_token_drop(&o,actor,hash) or_return
        dropped:=hash
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,{},actor,now,allocator,"token %s dropped",short(dropped[:]))}
    }
    return .Busy
}

// Whether the token of secret gives scope in org now.
token_allows :: proc(b:Backing,org:kai.Org_Id,secret:[32]u8,scope:Scope,now:i64,allocator:=context.temp_allocator) -> bool {
    o,_,e:=org_load(b,org,allocator)
    return e==.None && org_token_allows(&o,secret,scope,now)
}

// Sets who writes the org's cache: an admin's.
policy_set :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,policy:Cache_Policy,now:i64,allocator:=context.temp_allocator) -> Error {
    if policy>max(Cache_Policy) {return .Invalid_Argument}
    words:=POLICY_WORDS
    for _ in 0..<UPDATE_TRIES {
        o,version:=org_load(b,org,allocator) or_return
        if !is_admin(&o,actor) {return .Unauthorized}
        if o.cache_policy==policy {return .None}
        o.cache_policy=policy
        if e:=org_save(b,&o,version,allocator);e!=.Conflict {return logged(e,b,org,{},actor,now,allocator,"the cache is written by %s",words[policy])}
    }
    return .Busy
}
