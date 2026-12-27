package authority

import "base:runtime"
import "core:strings"
import "mirai:kai"

Owner_Kind :: enum u8 {User,Team}
Owner :: struct #packed {kind:Owner_Kind,id:[16]u8}
Visibility :: enum u8 {Private,Public}
Team_Access :: enum u8 {Inherit,Explicit_Only}
Repo_Member :: struct {user:kai.Principal_Id,role:kai.Role}
Repo :: struct {
    id:kai.Repo_Id,
    owner:Owner,
    name:string,
    visibility:Visibility,
    team_access:Team_Access,
    members:[dynamic]Repo_Member,
    invites:[dynamic]Invite,
}

user_owner :: proc(user:kai.Principal_Id) -> Owner {return {.User,([16]u8)(user)}}
team_owner :: proc(team:kai.Team_Id) -> Owner {return {.Team,([16]u8)(team)}}
owner_valid :: proc(owner:Owner) -> bool {return owner.id!={} && owner.kind<=.Team}

owner_role :: proc(b:Backing,owner:Owner,user:kai.Principal_Id) -> kai.Role {
    if user=={} || !owner_valid(owner) {return .None}
    if owner.kind==.User {return owner.id==([16]u8)(user)?.Admin:.None}
    o,e:=team_read(b,kai.Team_Id(owner.id))
    return e==.None?team_role(&o,user):.None
}

repo_grant :: proc(r:^Repo,user:kai.Principal_Id,inherited:kai.Role) -> kai.Role {
    if user=={} {return .None}
    if inherited==.Admin || r.owner==user_owner(user) {return .Admin}
    for x in r.members {if x.user==user {return x.role}}
    if r.owner.kind==.Team && r.team_access==.Inherit {return inherited}
    return .None
}

repo_role :: proc(b:Backing,r:^Repo,user:kai.Principal_Id) -> kai.Role {
    grant:=repo_grant(r,user,owner_role(b,r.owner,user))
    return grant==.None && r.visibility==.Public?.Reader:grant
}

repo_is_member :: proc(b:Backing,r:^Repo,user:kai.Principal_Id) -> bool {
    return repo_grant(r,user,owner_role(b,r.owner,user))!=.None
}

@(private)
repo_encode :: proc(o:^Repo,a:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Repo,a)
    kai.write_value(&w,o.id)
    kai.write_value(&w,o.owner)
    kai.write_sized(&w,o.name)
    kai.write_value(&w,o.visibility)
    kai.write_value(&w,o.team_access)
    kai.write_value(&w,u16le(len(o.members)))
    for x in o.members {kai.write_value(&w,x.user);kai.write_value(&w,x.role)}
    invites_write(&w,o.invites[:])
    return
}

@(private)
repo_decode :: proc(body:[]u8,a:runtime.Allocator) -> (o:Repo,error:Error) {
    r:=kai.Reader{data=body}
    o.id=kai.read_value(&r,kai.Repo_Id)
    o.owner=kai.read_value(&r,Owner)
    o.name=kai.read_sized(&r)
    o.visibility=kai.read_value(&r,Visibility)
    o.team_access=kai.read_value(&r,Team_Access)
    n:=int(kai.read_value(&r,u16le))
    if o.id=={} || !owner_valid(o.owner) || !kai.repo_name_valid(o.name) || o.visibility>max(Visibility) || o.team_access>max(Team_Access) || n>REPO_ROLES_MAX {return {},.Corrupt}
    o.members=make([dynamic]Repo_Member,a)
    for _ in 0..<n {
        x:=Repo_Member{kai.read_value(&r,kai.Principal_Id),kai.read_value(&r,kai.Role)}
        if x.user=={} || !member_role(x.role) {return {},.Corrupt}
        for m in o.members {if x.user==m.user {return {},.Corrupt}}
        insert(&o.members,len(o.members),x,REPO_ROLES_MAX) or_return
    }
    o.invites=invites_read(&r,a) or_return
    if r.short || r.at!=len(body) {return {},.Corrupt}
    return
}

@(private)
Repo_Op :: enum {Create,Update,Set_Visibility,Set_Access,Transfer,Delete,Set,Remove,Invite_Make,Invite_Drop,Redeem}
@(private)
Repo_Change :: struct {op:Repo_Op,doc:Repo,m:Repo_Member,invite:Invite,role:^kai.Role}

@(private)
repo_change :: proc(b:Backing,id:kai.Repo_Id,who:Actor,now:i64,q:Repo_Change) -> Error {
    if id=={} {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        c,cv:=catalog_load(b) or_return
        actor:=actor_id(b,who)
        if actor=={} {return .Unauthorized}
        o,v,e:=repo_load(b,id,context.temp_allocator)
        old:=o.owner
        if q.op==.Create {
            if e==.None {return .Exists}
            if e!=.Missing {return e}
            // Reuse is safe only after the previous store and side documents
            // have been collected. A crash can leave refs without a repo.
            for name in repo_doc_names(b,id) or_return {
                _,_,held:=b.get(b.data,name,context.temp_allocator)
                if held==.None {return .Busy}
                if held!=.Missing {return held}
            }
            if owner_role(b,q.doc.owner,actor)<.Writer {return .Unauthorized}
            o=q.doc
            o.members=make([dynamic]Repo_Member,context.temp_allocator)
            o.invites=make([dynamic]Invite,context.temp_allocator)
        } else {
            e or_return
            if repo_role(b,&o,actor)!=.Admin && q.op!=.Redeem && !(q.op==.Remove && q.m.user==actor) {return .Unauthorized}
        }
        switch q.op {
        case .Create:
        case .Update: o.name,o.visibility,o.team_access=q.doc.name,q.doc.visibility,q.doc.team_access
        case .Set_Visibility: o.visibility=q.doc.visibility
        case .Set_Access: o.team_access=q.doc.team_access
        case .Transfer:
            if owner_role(b,o.owner,actor)!=.Admin || owner_role(b,q.doc.owner,actor)!=.Admin {return .Unauthorized}
            o.owner=q.doc.owner
        case .Delete: clear(&o.invites)
        case .Invite_Make:
            x:=q.invite
            x.by=actor
            invite_add(&o.invites,x,now) or_return
        case .Invite_Drop: invite_remove(&o.invites,q.invite.id) or_return
        case .Set,.Remove,.Redeem:
            m:=q.m
            if q.op==.Redeem {
                if repo_is_member(b,&o,actor) {return .Exists}
                m.user=actor
                m.role=invite_use(&o.invites,q.invite.hash,now) or_return
                q.role^=m.role
            }
            if m.user=={} || q.op!=.Remove && !member_role(m.role) {return .Invalid_Argument}
            at:=-1
            for x,i in o.members {if x.user==m.user {at=i}}
            if q.op==.Remove {
                if at<0 {return .Missing}
                ordered_remove(&o.members,at)
            } else if at>=0 {
                o.members[at]=m
            } else {insert(&o.members,len(o.members),m,REPO_ROLES_MAX) or_return}
            if q.op==.Remove || m.role!=.Admin {
                #reverse for x,i in o.invites {if x.by==m.user {ordered_remove(&o.invites,i)}}
            }
        }
        if !owner_valid(o.owner) || !kai.repo_name_valid(o.name) || o.visibility>max(Visibility) || o.team_access>max(Team_Access) {return .Invalid_Argument}
        index_invites(&c,{.Repo,([16]u8)(id)},o.invites[:]) or_return
        doc:[]u8
        if q.op!=.Delete {doc=repo_bytes(&o) or_return}
        if q.op==.Create || q.op==.Update || q.op==.Transfer || q.op==.Delete {
            for x,i in c.repos {if x.repo_id==id {ordered_remove(&c.repos,i);break}}
            if q.op!=.Delete {
                if _,taken:=catalog_repo(&c,o.owner,o.name);taken {return .Exists}
                lower:=strings.to_lower(o.name,context.temp_allocator)
                insert(&c.repos,len(c.repos),{o.owner,lower,id},REPOS_MAX) or_return
            }
        }
        if se:=catalog_commit(b,&c,cv,{.Repo,([16]u8)(id),v,doc});se!=.Conflict {
            if se==.None && q.op==.Transfer {logged_as(.None,b,old.id,id,who,now,context.temp_allocator,"transferred %s to %v",o.name,o.owner)}
            return logged_as(se,b,o.owner.id,id,who,now,context.temp_allocator,"repo %s %v %v",o.name,q.op,q.m.user)
        }
    }
    return .Busy
}

repo_create :: proc(b:Backing,key:kai.Key,x:Repo,now:i64) -> Error {
    return repo_change(b,x.id,{device=key},now,{op=.Create,doc=x})
}
repo_create_as :: proc(b:Backing,actor:kai.Principal_Id,x:Repo,now:i64) -> Error {
    return repo_change(b,x.id,{principal=actor},now,{op=.Create,doc=x})
}
repo_update :: proc(b:Backing,key:kai.Key,x:Repo,now:i64) -> Error {
    return repo_change(b,x.id,{device=key},now,{op=.Update,doc=x})
}
repo_update_as :: proc(b:Backing,actor:kai.Principal_Id,x:Repo,now:i64) -> Error {
    return repo_change(b,x.id,{principal=actor},now,{op=.Update,doc=x})
}
repo_set_visibility :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,visibility:Visibility,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Set_Visibility,doc={visibility=visibility}})
}
repo_set_team_access :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,access:Team_Access,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Set_Access,doc={team_access=access}})
}
repo_transfer :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,owner:Owner,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Transfer,doc={owner=owner}})
}
repo_transfer_as :: proc(b:Backing,id:kai.Repo_Id,actor:kai.Principal_Id,owner:Owner,now:i64) -> Error {
    return repo_change(b,id,{principal=actor},now,{op=.Transfer,doc={owner=owner}})
}
repo_member_set :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,m:Repo_Member,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Set,m=m})
}
repo_member_set_as :: proc(b:Backing,id:kai.Repo_Id,actor:kai.Principal_Id,m:Repo_Member,now:i64) -> Error {
    return repo_change(b,id,{principal=actor},now,{op=.Set,m=m})
}
repo_member_remove :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,user:kai.Principal_Id,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Remove,m={user=user}})
}
repo_member_remove_as :: proc(b:Backing,id:kai.Repo_Id,actor:kai.Principal_Id,user:kai.Principal_Id,now:i64) -> Error {
    return repo_change(b,id,{principal=actor},now,{op=.Remove,m={user=user}})
}
repo_delete :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Delete})
}

repo_bytes :: proc(o:^Repo,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=repo_encode(o,allocator)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

repo_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (o:Repo,error:Error) {
    return repo_decode(body_of(bytes,.Repo) or_return,allocator)
}

@(private)
repo_load :: proc(b:Backing,id:kai.Repo_Id,a:runtime.Allocator) -> (o:Repo,v:Version,error:Error) {
    body,version:=load(b,doc_name("repo",id),.Repo,a) or_return
    o=repo_decode(body,a) or_return
    if o.id!=id {return {},{},.Corrupt}
    return o,version,.None
}

repo_read :: proc(b:Backing,id:kai.Repo_Id,allocator:=context.temp_allocator) -> (o:Repo,error:Error) {
    _=catalog_read(b) or_return
    o,_=repo_load(b,id,allocator) or_return
    return
}

repo_invite_make :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,x:Invite,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Invite_Make,invite=x})
}
repo_invite_make_as :: proc(b:Backing,id:kai.Repo_Id,actor:kai.Principal_Id,x:Invite,now:i64) -> Error {
    return repo_change(b,id,{principal=actor},now,{op=.Invite_Make,invite=x})
}
repo_invite_drop :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,invite:[16]u8,now:i64) -> Error {
    return repo_change(b,id,{device=key},now,{op=.Invite_Drop,invite={id=invite}})
}
repo_invite_drop_as :: proc(b:Backing,id:kai.Repo_Id,actor:kai.Principal_Id,invite:[16]u8,now:i64) -> Error {
    return repo_change(b,id,{principal=actor},now,{op=.Invite_Drop,invite={id=invite}})
}
repo_invite_redeem :: proc(b:Backing,id:kai.Repo_Id,key:kai.Key,hash:[32]u8,now:i64) -> (role:kai.Role,error:Error) {
    error=repo_change(b,id,{device=key},now,{op=.Redeem,invite={hash=hash},role=&role})
    return
}
repo_invite_redeem_as :: proc(b:Backing,id:kai.Repo_Id,actor:kai.Principal_Id,hash:[32]u8,now:i64) -> (role:kai.Role,error:Error) {
    error=repo_change(b,id,{principal=actor},now,{op=.Redeem,invite={hash=hash},role=&role})
    return
}
