package authority

import "base:runtime"
import "mirai:kai"

Device :: struct {key:kai.Key,name:string,added_at:i64,revoked:bool}
User :: struct {id:kai.Principal_Id,handle:string,name:string,devices:[dynamic]Device}
DEVICES_MAX :: 256

handle_valid :: proc(handle:string) -> bool {
    if len(handle)==0 || len(handle)>kai.NAME_MAX {return false}
    for ch in handle {
        switch ch {
        case 'a'..='z','A'..='Z','0'..='9','-','_','.':
        case: return false
        }
    }
    return handle!="." && handle!=".."
}

@(private)
user_encode :: proc(u:^User,a:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.User,a)
    kai.write_value(&w,u.id)
    kai.write_sized(&w,u.handle)
    kai.write_sized(&w,u.name)
    kai.write_value(&w,u16le(len(u.devices)))
    for d in u.devices {
        kai.write_value(&w,d.key)
        kai.write_sized(&w,d.name)
        kai.write_value(&w,i64le(d.added_at))
        kai.write_value(&w,u8(d.revoked))
    }
    return
}

@(private)
user_decode :: proc(body:[]u8,a:runtime.Allocator) -> (u:User,error:Error) {
    r:=kai.Reader{data=body}
    u.id=kai.read_value(&r,kai.Principal_Id)
    u.handle=kai.read_sized(&r)
    u.name=kai.read_sized(&r)
    n:=int(kai.read_value(&r,u16le))
    if u.id=={} || !handle_valid(u.handle) || !kai.name_valid(u.name) || n<1 || n>DEVICES_MAX {return {},.Corrupt}
    u.devices=make([dynamic]Device,a)
    for _ in 0..<n {
        d:=Device{key=kai.read_value(&r,kai.Key),name=kai.read_sized(&r),added_at=i64(kai.read_value(&r,i64le))}
        flag:=kai.read_value(&r,u8)
        if flag>1 || d.key=={} || !kai.name_valid(d.name) {return {},.Corrupt}
        d.revoked=flag==1
        for held in u.devices {if held.key==d.key {return {},.Corrupt}}
        insert(&u.devices,len(u.devices),d,DEVICES_MAX) or_return
    }
    if r.short || r.at!=len(body) {return {},.Corrupt}
    return
}

// A revoked binding remains authoritative even when a host also knows the key.
// Conflicting identities and unreadable local state fail closed.
device_lookup :: proc(b:Backing,key:kai.Key) -> (user:kai.Principal_Id,revoked:bool) {
    if key=={} {return}
    user,revoked=resolve(b.accounts,key)
    if revoked || b.get==nil {return}
    c,e:=catalog_read(b)
    if e!=.None {return {},true}
    for x in c.devices {
        if x.key!=key {continue}
        if user!={} && user!=x.user_id {return {},true}
        u,_,ue:=user_load(b,x.user_id,context.temp_allocator)
        if ue!=.None {return {},true}
        for d in u.devices {if d.key==key {return u.id,d.revoked}}
        return {},true
    }
    return
}

user_of :: proc(b:Backing,key:kai.Key) -> kai.Principal_Id {
    user,revoked:=device_lookup(b,key)
    return revoked?{}:user
}

user_create :: proc(b:Backing,id:kai.Principal_Id,handle,name:string,first:Device) -> Error {
    return user_change(b,id,.Create,first,handle,name)
}

user_device_add :: proc(b:Backing,id:kai.Principal_Id,d:Device) -> Error {
    return user_change(b,id,.Add,d,"","")
}

user_device_revoke :: proc(b:Backing,id:kai.Principal_Id,key:kai.Key) -> Error {
    return user_change(b,id,.Revoke,{key=key},"","")
}

user_rename :: proc(b:Backing,id:kai.Principal_Id,handle,name:string) -> Error {
    return user_change(b,id,.Rename,{},handle,name)
}

user_profile :: proc(b:Backing,id:kai.Principal_Id,key:kai.Key,name,device:string) -> Error {
    return user_change(b,id,.Profile,{key=key,name=device},"",name)
}

@(private)
user_change :: proc(b:Backing,id:kai.Principal_Id,op:enum {Create,Add,Revoke,Rename,Profile},d:Device,handle,name:string) -> Error {
    if id=={} {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        c,cv:=catalog_load(b) or_return
        u,v,e:=user_load(b,id,context.temp_allocator)
        if op==.Create {
            if e==.None {return .Exists}
            if e!=.Missing {return e}
            u={id=id,devices=make([dynamic]Device,context.temp_allocator)}
        } else {e or_return}
        if op==.Create || op==.Rename {
            if !kai.name_valid(name) {return .Invalid_Argument}
            index_handle(&c,handle,user_owner(id)) or_return
            u.handle,u.name=handle,name
        }
        if op==.Create || op==.Add {
            if d.key=={} || !kai.name_valid(d.name) || d.revoked {return .Invalid_Argument}
            ext,revoked:=resolve(b.accounts,d.key)
            if revoked || ext!={} && ext!=id {return .Unauthorized}
            for x in c.devices {if x.key==d.key {return .Exists}}
            insert(&u.devices,len(u.devices),d,DEVICES_MAX) or_return
            if _,ae:=append(&c.devices,Device_Entry{d.key,id});ae!=nil {return .Out_Of_Memory}
        }
        if op==.Profile {
            if !kai.name_valid(name) || !kai.name_valid(d.name) {return .Invalid_Argument}
            found:=false
            for &x in u.devices {
                if x.key==d.key && !x.revoked {x.name,found=d.name,true}
            }
            if !found {return .Unauthorized}
            u.name=name
        }
        if op==.Revoke {
            active,at:=0,-1
            for x,i in u.devices {
                if !x.revoked {active+=1}
                if x.key==d.key {at=i}
            }
            if at<0 {return .Missing}
            if u.devices[at].revoked {return .None}
            if active<=1 {return .Last_Admin}
            u.devices[at].revoked=true
        }
        doc:=user_bytes(&u) or_return
        if se:=catalog_commit(b,&c,cv,{.User,([16]u8)(id),v,doc});se!=.Conflict {return se}
    }
    return .Busy
}

user_bytes :: proc(o:^User,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=user_encode(o,allocator)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

user_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (o:User,error:Error) {
    return user_decode(body_of(bytes,.User) or_return,allocator)
}

@(private)
user_load :: proc(b:Backing,id:kai.Principal_Id,a:runtime.Allocator) -> (o:User,v:Version,error:Error) {
    body,version:=load(b,doc_name("user",id),.User,a) or_return
    o=user_decode(body,a) or_return
    if o.id!=id {return {},{},.Corrupt}
    return o,version,.None
}

user_read :: proc(b:Backing,id:kai.Principal_Id,allocator:=context.temp_allocator) -> (o:User,error:Error) {
    _=catalog_read(b) or_return
    o,_=user_load(b,id,allocator) or_return
    return
}
