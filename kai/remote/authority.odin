package remote

import "base:runtime"
import "core:slice"
import "core:strings"
import "mirai:kai"
import "mirai:kai/authority"

Account :: struct {user:authority.User_Public,teams:[]kai.Team_Id,repos:[]kai.Repo_Id}
Redemption :: struct #packed {scope:authority.Invite_Scope,role:kai.Role}

@(private)
id_reply :: proc(l:^Session,kind:kai.Msg,w:^kai.Writer) -> (id:kai.Principal_Id,error:kai.Error) {
    data:=send(l,kind,w) or_return
    if len(data)!=len(id) {return {},session_fail(l,.Corrupt)}
    copy(id[:],data)
    if id=={} {return {},session_fail(l,.Corrupt)}
    return
}

// An account just made. Its recovery code is said this once: the server keeps
// its hash alone.
Registration :: struct {user:kai.Principal_Id,recovery_code:string}

RECOVERY_CODE_LENGTH :: 32 // 26 symbols of base32 in groups of four

user_register :: proc(l:^Session,handle,name,device:string,operator:=[32]u8{}) -> (made:Registration,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,handle)
    kai.write_sized(&w,name)
    kai.write_sized(&w,device)
    kai.write_value(&w,operator)
    data:=send(l,.User_Register,&w) or_return
    r:=kai.Reader{data=data}
    made.user=kai.read_value(&r,kai.Principal_Id)
    code:=kai.read_sized(&r)
    if r.short || r.at!=len(data) || made.user=={} || len(code)!=RECOVERY_CODE_LENGTH {return {},session_fail(l,.Corrupt)}
    for c in transmute([]u8)code {
        if !(c>='A' && c<='Z' || c>='2' && c<='7' || c=='-') {return {},session_fail(l,.Corrupt)}
    }
    made.recovery_code=strings.clone(code,context.temp_allocator)
    return
}

@(private)
ids_read :: proc(r:^kai.Reader,$T:typeid,a:runtime.Allocator) -> (list:[]T,error:kai.Error) {
    n:=int(kai.read_value(r,u16le))
    if r.short || !kai.count_fits(r,u64(n),size_of(T)) {return nil,.Corrupt}
    e:runtime.Allocator_Error
    list,e=make([]T,n,a)
    if e!=nil {return nil,.Out_Of_Memory}
    for &x in list {
        x=kai.read_value(r,T)
        if x=={} {delete(list,a);return nil,.Corrupt}
    }
    return
}

user_read :: proc(l:^Session,allocator:=context.temp_allocator) -> (account:Account,error:kai.Error) {
    data:=call(l,.User_Read,nil) or_return
    r:=kai.Reader{data=data}
    bytes:=kai.read_bytes(&r,int(kai.read_value(&r,u32le)))
    if r.short {return {},session_fail(l,.Corrupt)}
    doc,ce:=slice.clone(bytes,allocator)
    if ce!=nil {return {},.Out_Of_Memory}
    u,e:=authority.user_public_of_bytes(doc,allocator)
    if e!=.None {
        delete(doc,allocator)
        if e==.Out_Of_Memory {return {},.Out_Of_Memory}
        return {},session_fail(l,.Corrupt)
    }
    account.user=u
    account.teams=ids_read(&r,kai.Team_Id,allocator) or_return
    account.repos=ids_read(&r,kai.Repo_Id,allocator) or_return
    if r.at!=len(data) {return {},session_fail(l,.Corrupt)}
    return
}

user_device_revoke :: proc(l:^Session,key:kai.Key) -> kai.Error {
    w:=body_make(key)
    _,e:=send(l,.User_Device_Revoke,&w)
    return e
}

@(private)
code_reply :: proc(l:^Session,data:[]u8) -> (string,kai.Error) {
    if _,ok:=authority.code_hash(string(data));!ok {return "",session_fail(l,.Corrupt)}
    return strings.clone(string(data),context.temp_allocator),.None
}

team_create :: proc(l:^Session,id:kai.Team_Id,handle,name:string) -> kai.Error {
    w:=body_make(id)
    kai.write_sized(&w,handle)
    kai.write_sized(&w,name)
    _,e:=send(l,.Team_Create,&w)
    return e
}

repo_create :: proc(l:^Session,x:authority.Repo) -> kai.Error {
    w:=body_make(x.id)
    kai.write_value(&w,x.owner)
    return repo_write(l,.Repo_Create,&w,x)
}
repo_update :: proc(l:^Session,x:authority.Repo) -> kai.Error {
    w:=body_make(x.id)
    return repo_write(l,.Repo_Update,&w,x)
}
@(private)
repo_write :: proc(l:^Session,kind:kai.Msg,w:^kai.Writer,x:authority.Repo) -> kai.Error {
    kai.write_value(w,x.visibility)
    kai.write_value(w,x.team_access)
    kai.write_sized(w,x.name)
    _,e:=send(l,kind,w)
    return e
}

repo_read :: proc(l:^Session,id:kai.Repo_Id,allocator:=context.temp_allocator) -> (x:authority.Repo,doc:[]u8,error:kai.Error) {
    w:=body_make(id)
    bytes:=send(l,.Repo_Read,&w) or_return
    ce:runtime.Allocator_Error
    doc,ce=slice.clone(bytes,allocator)
    if ce!=nil {return {},nil,.Out_Of_Memory}
    ae:authority.Error
    x,ae=authority.repo_of_bytes(doc,allocator)
    if ae!=.None || x.id!=id {
        delete(doc,allocator)
        if ae==.Out_Of_Memory {return {},nil,.Out_Of_Memory}
        return {},nil,session_fail(l,.Corrupt)
    }
    return
}

repo_list :: proc(l:^Session,handle:="",allocator:=context.temp_allocator) -> (ids:[]kai.Repo_Id,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,handle)
    data:=send(l,.Repo_List,&w) or_return
    r:=kai.Reader{data=data}
    ids=ids_read(&r,kai.Repo_Id,allocator) or_return
    if r.at!=len(data) {return nil,session_fail(l,.Corrupt)}
    return
}

repo_delete :: proc(l:^Session,id:kai.Repo_Id) -> kai.Error {
    w:=body_make(id)
    _,e:=send(l,.Repo_Delete,&w)
    return e
}

repo_transfer :: proc(l:^Session,id:kai.Repo_Id,owner:authority.Owner) -> kai.Error {
    w:=body_make(id)
    kai.write_value(&w,owner)
    _,e:=send(l,.Repo_Transfer,&w)
    return e
}

invite_make :: proc(l:^Session,scope:authority.Invite_Scope,role:kai.Role,seconds:u32=INVITE_SECONDS,max_uses:u16=1,label:="") -> (code:string,error:kai.Error) {
    w:=body_make(scope)
    kai.write_value(&w,role)
    kai.write_value(&w,u32le(seconds))
    kai.write_value(&w,u16le(max_uses))
    kai.write_sized(&w,label)
    data:=send(l,.Invite_Make,&w) or_return
    return code_reply(l,data)
}

invite_drop :: proc(l:^Session,scope:authority.Invite_Scope,id:[16]u8) -> kai.Error {
    w:=body_make(scope)
    kai.write_value(&w,id)
    _,e:=send(l,.Invite_Drop,&w)
    return e
}

invite_redeem :: proc(l:^Session,code:string,handle:="",name:="",device:="") -> (x:Redemption,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,code)
    kai.write_sized(&w,handle)
    kai.write_sized(&w,name)
    kai.write_sized(&w,device)
    data:=send(l,.Invite_Redeem,&w) or_return
    r:=kai.Reader{data=data}
    x=kai.read_value(&r,Redemption)
    if r.short || r.at!=len(data) || x.scope.id=={} || x.scope.kind>max(authority.Invite_Kind) || x.role<.Reader || x.role>.Admin {return {},session_fail(l,.Corrupt)}
    return
}

team_member_set :: proc(l:^Session,id:kai.Team_Id,m:authority.Team_Member) -> kai.Error {
    w:=body_make(id)
    kai.write_value(&w,m.user)
    kai.write_value(&w,m.role)
    _,e:=send(l,.Team_Member_Set,&w)
    return e
}
team_member_remove :: proc(l:^Session,id:kai.Team_Id,user:kai.Principal_Id) -> kai.Error {
    w:=body_make(id)
    kai.write_value(&w,user)
    _,e:=send(l,.Team_Member_Remove,&w)
    return e
}

repo_member_set :: proc(l:^Session,id:kai.Repo_Id,m:authority.Repo_Member) -> kai.Error {
    w:=body_make(id)
    kai.write_value(&w,m.user)
    kai.write_value(&w,m.role)
    _,e:=send(l,.Repo_Member_Set,&w)
    return e
}
repo_member_remove :: proc(l:^Session,id:kai.Repo_Id,user:kai.Principal_Id) -> kai.Error {
    w:=body_make(id)
    kai.write_value(&w,user)
    _,e:=send(l,.Repo_Member_Remove,&w)
    return e
}

user_find :: proc(l:^Session,handle:string) -> (id:kai.Principal_Id,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,handle)
    return id_reply(l,.User_Find,&w)
}

machine_profile_update :: proc(t:^Machine,name,device:string) -> kai.Error {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,name)
    kai.write_sized(&w,device)
    if _,e:=send(&l,.User_Profile,&w);e!=.None {return machine_said(t,&l,e)}
    return machine_refresh(t,&l)
}

token_repos :: proc(l:^Session,team:kai.Team_Id) -> (ids:[]kai.Repo_Id,error:kai.Error) {
    w:=body_make(team)
    data:=send(l,.Token_Repos,&w) or_return
    r:=kai.Reader{data=data}
    ids=ids_read(&r,kai.Repo_Id,context.temp_allocator) or_return
    if r.at!=len(data) {return nil,.Corrupt}
    return
}

Directory :: struct {handle:string,members:[dynamic]Directory_Member}
Directory_Member :: struct {user:authority.User_Public,role:kai.Role}

@(private)
directory_name :: proc(scope:authority.Invite_Scope) -> string {
    return cached_name(scope.kind==.Repo?"people-r-":"people-t-",scope.id)
}

machine_directory :: proc(t:^Machine,scope:authority.Invite_Scope) -> (o:Directory) {
    _,data,e:=kai.told_get(t.store,directory_name(scope))
    if e!=.None {return}
    o,_=directory_read(data)
    return
}

@(private)
directory_read :: proc(data:[]u8) -> (o:Directory,error:kai.Error) {
    r:=kai.Reader{data=data}
    o.handle=kai.read_sized(&r)
    o.members=make([dynamic]Directory_Member,context.temp_allocator)
    for !r.short && r.at<len(data) {
        m:Directory_Member
        u:=&m.user
        u.id=kai.read_value(&r,kai.Principal_Id)
        m.role=kai.read_value(&r,kai.Role)
        u.handle=kai.read_sized(&r)
        u.name=kai.read_sized(&r)
        u.devices=make([dynamic]authority.Device,context.temp_allocator)
        for !r.short {
            key:=kai.read_value(&r,kai.Key)
            if key=={} {break}
            append(&u.devices,authority.Device{key=key,name=kai.read_sized(&r)})
        }
        append(&o.members,m)
    }
    if r.short || !authority.handle_formed(o.handle) {return {},.Corrupt}
    return
}

machine_directory_refresh :: proc(t:^Machine,l:^Session,scope:authority.Invite_Scope) -> (o:Directory,error:kai.Error) {
    w:=body_make(scope)
    data:=send(l,.Directory,&w) or_return
    o=directory_read(data) or_return
    kai.told_set(t.store,directory_name(scope),nil,data) or_return
    return
}

// Refresh the authenticated device list without reloading every repo.
machine_devices_refresh :: proc(t:^Machine,l:^Session,owner:authority.Owner) -> kai.Error {
    a:=user_read(l) or_return
    if a.user.id!=t.user_id || t.server!=l.server {return .Unauthorized}
    if owner.kind==.Team {
        team:=kai.Team_Id(owner.id)
        if slice.contains(a.teams,team) {
            machine_team_refresh(t,l,team,l.server) or_return
        } else {kai.told_remove(t.store,team_name(team)) or_return}
    }
    doc,e:=authority.user_public_bytes(&a.user)
    if e!=.None {return .Corrupt}
    return kai.told_set(t.store,cached_name("user-",t.user_id),nil,doc)
}

web_token :: proc(l:^Session) -> (token,origin:string,error:kai.Error) {
    data:=call(l,.Web_Token,nil) or_return
    r:=kai.Reader{data=data}
    token=kai.read_sized(&r)
    origin=kai.read_sized(&r)
    secret:[32]u8
    if r.short || r.at!=len(data) || !kai.hex_parse(token,secret[:]) {return "","",session_fail(l,.Corrupt)}
    return strings.clone(token,context.temp_allocator),strings.clone(origin,context.temp_allocator),.None
}

machine_web_token :: proc(t:^Machine) -> (token,origin:string,error:kai.Error) {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    token,origin,error=web_token(&l)
    return token,origin,machine_said(t,&l,error)
}
