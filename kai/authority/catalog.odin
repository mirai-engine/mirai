package authority

import "base:runtime"
import "core:bytes"
import "core:strings"
import "mirai:kai"

Handle_Entry :: struct {handle_lower:string,owner:Owner}
Repo_Entry :: struct {owner:Owner,name_lower:string,repo_id:kai.Repo_Id}
Device_Entry :: struct {key:kai.Key,user_id:kai.Principal_Id}
Invite_Entry :: struct {code_hash:[32]u8,scope_kind:Invite_Kind,scope_id:[16]u8}

Catalog :: struct {
    handles:[dynamic]Handle_Entry,
    repos:[dynamic]Repo_Entry,
    devices:[dynamic]Device_Entry,
    invites:[dynamic]Invite_Entry,
    passkey_owner:map[string]kai.Principal_Id, // binary credential ID
    google_owner:map[[32]u8]kai.Principal_Id,
    generation:u64,
    pending:Pending,
}

// One conditional write publishes the index and a redo record together.
// A reader can finish a write interrupted between catalog and document.
// The target path is derived from a checked kind and id, never from free text.
@(private)
Pending :: struct {kind:Doc_Kind,id:[16]u8,expect:Version,doc:[]u8}

@(private)
catalog_encode :: proc(c:^Catalog) -> (w:kai.Writer) {
    w=doc_writer(.Catalog,context.temp_allocator)
    kai.write_value(&w,u64le(c.generation))
    kai.write_value(&w,u32le(len(c.handles)))
    for x in c.handles {kai.write_sized(&w,x.handle_lower);kai.write_value(&w,x.owner)}
    kai.write_value(&w,u32le(len(c.repos)))
    for x in c.repos {kai.write_value(&w,x.owner);kai.write_sized(&w,x.name_lower);kai.write_value(&w,x.repo_id)}
    kai.write_value(&w,u32le(len(c.devices)))
    for x in c.devices {kai.write_value(&w,x.key);kai.write_value(&w,x.user_id)}
    kai.write_value(&w,u32le(len(c.invites)))
    for x in c.invites {kai.write_value(&w,x.code_hash);kai.write_value(&w,x.scope_kind);kai.write_value(&w,x.scope_id)}
    kai.write_value(&w,u32le(len(c.passkey_owner)))
    for id,user in c.passkey_owner {kai.write_sized(&w,id);kai.write_value(&w,user)}
    // 0xff cannot be a pending kind, even in a v2 redo record awaiting replay.
    if len(c.google_owner)>0 {
        kai.write_value(&w,u8(0xff))
        kai.write_value(&w,u32le(len(c.google_owner)))
        for digest,user in c.google_owner {kai.write_value(&w,digest);kai.write_value(&w,user)}
    }
    kai.write_value(&w,c.pending.kind)
    if c.pending.kind!=.None {
        kai.write_value(&w,c.pending.id)
        kai.write_value(&w,c.pending.expect)
        kai.write_bytes(&w,c.pending.doc)
    }
    return
}

@(private)
index_passkey :: proc(c:^Catalog,id:string,user:kai.Principal_Id) -> Error {
    if _,e:=map_insert(&c.passkey_owner,id,user);e!=nil {return .Out_Of_Memory}
    return .None
}

@(private)
catalog_decode :: proc(body:[]u8,a:runtime.Allocator) -> (c:Catalog,error:Error) {
    r:=kai.Reader{data=body}
    c.generation=u64(kai.read_value(&r,u64le))
    c.handles=make([dynamic]Handle_Entry,a)
    c.repos=make([dynamic]Repo_Entry,a)
    c.devices=make([dynamic]Device_Entry,a)
    c.invites=make([dynamic]Invite_Entry,a)
    n:=int(kai.read_value(&r,u32le))
    for _ in 0..<n {
        x:=Handle_Entry{kai.read_sized(&r),kai.read_value(&r,Owner)}
        if r.short || !handle_formed(x.handle_lower) || !owner_valid(x.owner) {return {},.Corrupt}
        if _,e:=append(&c.handles,x);e!=nil {return {},.Out_Of_Memory}
    }
    n=int(kai.read_value(&r,u32le))
    for _ in 0..<n {
        x:=Repo_Entry{kai.read_value(&r,Owner),kai.read_sized(&r),kai.read_value(&r,kai.Repo_Id)}
        if r.short || x.repo_id=={} || !owner_valid(x.owner) || !kai.repo_name_valid(x.name_lower) {return {},.Corrupt}
        if _,e:=append(&c.repos,x);e!=nil {return {},.Out_Of_Memory}
    }
    n=int(kai.read_value(&r,u32le))
    for _ in 0..<n {
        x:=Device_Entry{kai.read_value(&r,kai.Key),kai.read_value(&r,kai.Principal_Id)}
        if r.short || x.user_id=={} || x.key=={} {return {},.Corrupt}
        if _,e:=append(&c.devices,x);e!=nil {return {},.Out_Of_Memory}
    }
    n=int(kai.read_value(&r,u32le))
    for _ in 0..<n {
        x:=Invite_Entry{kai.read_value(&r,[32]u8),kai.read_value(&r,Invite_Kind),kai.read_value(&r,[16]u8)}
        if r.short || x.code_hash=={} || x.scope_id=={} || x.scope_kind>max(Invite_Kind) {return {},.Corrupt}
        if _,e:=append(&c.invites,x);e!=nil {return {},.Out_Of_Memory}
    }
    c.passkey_owner=make(map[string]kai.Principal_Id,a)
    n=int(kai.read_value(&r,u32le))
    for _ in 0..<n {
        id:=kai.read_sized(&r)
        user:=kai.read_value(&r,kai.Principal_Id)
        if r.short || len(id)<1 || len(id)>256 || user=={} || id in c.passkey_owner {return {},.Corrupt}
        index_passkey(&c,id,user) or_return
    }
    c.google_owner=make(map[[32]u8]kai.Principal_Id,a)
    p:=&c.pending
    kind:=kai.read_value(&r,u8)
    if kind==0xff {
        n=int(kai.read_value(&r,u32le))
        if n==0 {return {},.Corrupt}
        for _ in 0..<n {
            digest:=kai.read_value(&r,[32]u8)
            user:=kai.read_value(&r,kai.Principal_Id)
            if r.short || digest=={} || user=={} || digest in c.google_owner {return {},.Corrupt}
            if _,e:=map_insert(&c.google_owner,digest,user);e!=nil {return {},.Out_Of_Memory}
        }
        kind=kai.read_value(&r,u8)
    }
    p.kind=Doc_Kind(kind)
    if p.kind!=.None {
        if p.kind<.User || p.kind>.Repo {return {},.Corrupt}
        p.id=kai.read_value(&r,[16]u8)
        p.expect=kai.read_value(&r,Version)
        if r.short || p.id=={} {return {},.Corrupt}
        p.doc=r.data[r.at:]
        if len(p.doc)>0 {_=body_of(p.doc,p.kind) or_return}
        else if p.kind!=.Repo {return {},.Corrupt}
    } else if r.short || r.at!=len(body) {return {},.Corrupt}
    return
}

@(private)
catalog_finish :: proc(b:Backing,c:^Catalog,v:Version) -> Error {
    p:=c.pending
    prefix:=p.kind==.User?"user":p.kind==.Team?"team":"repo"
    name:=doc_name(prefix,p.id)
    _,e:=b.put(b.data,name,p.doc,p.expect)
    if e==.Conflict {
        held,_,ge:=b.get(b.data,name,context.temp_allocator)
        if ge!=.None && ge!=.Missing {return ge}
        if !bytes.equal(held,p.doc) {
            _,current,ce:=b.get(b.data,"catalog",context.temp_allocator)
            ce or_return
            return current==v?.Corrupt:.None
        }
    } else {e or_return}
    c.pending={}
    w:=catalog_encode(c)
    // A concurrent reader may have already completed this very write.
    se:=save(b,"catalog",&w,v)
    return se==.Conflict?.None:se
}

@(private)
catalog_load :: proc(b:Backing,a:=context.temp_allocator) -> (c:Catalog,v:Version,error:Error) {
    for _ in 0..<UPDATE_TRIES {
        data,version,e:=b.get(b.data,"catalog",a)
        if e==.Missing {
            c.google_owner=make(map[[32]u8]kai.Principal_Id,a)
            c.passkey_owner=make(map[string]kai.Principal_Id,a)
            c.handles=make([dynamic]Handle_Entry,a)
            c.repos=make([dynamic]Repo_Entry,a)
            c.devices=make([dynamic]Device_Entry,a)
            c.invites=make([dynamic]Invite_Entry,a)
            return
        }
        if e!=.None {return {},{},e}
        c=catalog_decode(body_of(data,.Catalog) or_return,a) or_return
        if c.pending.kind==.None {return c,version,.None}
        catalog_finish(b,&c,version) or_return
    }
    return {},{},.Busy
}

catalog_read :: proc(b:Backing,allocator:=context.temp_allocator) -> (c:Catalog,error:Error) {
    c,_=catalog_load(b,allocator) or_return
    return
}

@(private)
catalog_commit :: proc(b:Backing,c:^Catalog,v:Version,p:Pending) -> Error {
    c.generation+=1
    c.pending=p
    w:=catalog_encode(c)
    if w.failed {return .Out_Of_Memory}
    if len(w.data)>DOCUMENT_MAX {return .Too_Large}
    next:=b.put(b.data,"catalog",w.data[:],v) or_return
    return catalog_finish(b,c,next)
}

catalog_passkey :: proc(c:^Catalog,credential_id:[]u8) -> (kai.Principal_Id,bool) {
    id,ok:=c.passkey_owner[string(credential_id)]
    return id,ok
}

catalog_owner :: proc(c:^Catalog,handle:string) -> (Owner,bool) {
    h:=strings.to_lower(strings.trim_prefix(handle,"@"),context.temp_allocator)
    for x in c.handles {if x.handle_lower==h {return x.owner,true}}
    return {},false
}

catalog_repo :: proc(c:^Catalog,owner:Owner,name:string) -> (kai.Repo_Id,bool) {
    n:=strings.to_lower(name,context.temp_allocator)
    for x in c.repos {if x.owner==owner && x.name_lower==n {return x.repo_id,true}}
    return {},false
}

catalog_invite :: proc(c:^Catalog,hash:[32]u8) -> (Invite_Scope,bool) {
    for x in c.invites {if x.code_hash==hash {return {x.scope_kind,x.scope_id},true}}
    return {},false
}

owners_list :: proc(b:Backing,teams_only:=false,allocator:=context.temp_allocator) -> (ids:[]kai.Team_Id,error:Error) {
    c:=catalog_read(b,allocator) or_return
    result:=make([dynamic]kai.Team_Id,allocator)
    for h in c.handles {
        if !teams_only || h.owner.kind==.Team {append(&result,kai.Team_Id(h.owner.id))}
    }
    return result[:],.None
}

teams_list :: proc(b:Backing,allocator:=context.temp_allocator) -> ([]kai.Team_Id,Error) {
    return owners_list(b,true,allocator)
}

@(private)
index_handle :: proc(c:^Catalog,handle:string,owner:Owner) -> Error {
    if !handle_valid(handle) {return .Invalid_Argument}
    lower:=strings.to_lower(handle,context.temp_allocator)
    // The ids of users and teams are one space.
    for x in c.handles {if x.owner.id==owner.id || x.handle_lower==lower {return .Exists}}
    if _,e:=append(&c.handles,Handle_Entry{lower,owner});e!=nil {return .Out_Of_Memory}
    return .None
}

// An empty owner selects the caller's real memberships. A named owner selects
// public repos only. Read each team once, without reloading the entire catalog
// for every document in the listing.
catalog_access :: proc(b:Backing,c:^Catalog,user:kai.Principal_Id,owner:Owner={}) -> (teams:[]kai.Team_Id,repos:[]kai.Repo_Id,error:Error) {
    a:=context.temp_allocator
    roles:=make(map[Owner]kai.Role,a)
    joined:=make([dynamic]kai.Team_Id,a)
    visible:=make([dynamic]kai.Repo_Id,a)
    if owner=={} {
        if user=={} {return nil,nil,.Unauthorized}
        for h in c.handles {
            if h.owner.kind!=.Team {continue}
            id:=kai.Team_Id(h.owner.id)
            team,_:=team_load(b,id,a) or_return
            role:=team_role(&team,user)
            if role!=.None {
                roles[h.owner]=role
                if _,e:=append(&joined,id);e!=nil {return nil,nil,.Out_Of_Memory}
            }
        }
    }
    for x in c.repos {
        if owner!={} && x.owner!=owner {continue}
        doc,_:=repo_load(b,x.repo_id,a) or_return
        if doc.owner!=x.owner {return nil,nil,.Corrupt}
        if owner!={}?doc.visibility==.Public:repo_grant(&doc,user,roles[x.owner])!=.None {
            if _,e:=append(&visible,x.repo_id);e!=nil {return nil,nil,.Out_Of_Memory}
        }
    }
    return joined[:],visible[:],.None
}

// Presence is scoped to one repo. Resolve membership once per principal
// and enumerate only active device bindings of those members.
repo_devices :: proc(b:Backing,doc:^Repo) -> (keys:[]kai.Key,error:Error) {
    c:=catalog_read(b) or_return
    users:=make(map[kai.Principal_Id]bool,context.temp_allocator)
    result:=make([dynamic]kai.Key,context.temp_allocator)
    team:Team
    if doc.owner.kind==.Team {team,_=team_load(b,kai.Team_Id(doc.owner.id),context.temp_allocator) or_return}
    for x in c.devices {
        if users[x.user_id] {continue}
        users[x.user_id]=true
        if repo_grant(doc,x.user_id,team_role(&team,x.user_id))==.None {continue}
        u,_:=user_load(b,x.user_id,context.temp_allocator) or_return
        for d in u.devices {
            if d.revoked {continue}
            if _,e:=append(&result,d.key);e!=nil {return nil,.Out_Of_Memory}
        }
    }
    return result[:],.None
}
