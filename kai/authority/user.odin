package authority

import "base:runtime"
import "mirai:kai"
import "core:crypto"

Device :: struct {key:kai.Key,name:string,added_at:i64,revoked:bool}
Passkey :: struct {id,public_key:[]u8,sign_count:u32,name:string,added_at:i64}
PASSKEYS_MAX :: 32
User :: struct {
    id:kai.Principal_Id,
    handle,name:string,
    devices:[dynamic]Device,
    passkeys:[dynamic]Passkey,
    recovery_hash:[32]u8,
}

@(private)
active_credentials :: proc(u:^User) -> int {
    n:=len(u.passkeys)
    for d in u.devices {if !d.revoked {n+=1}}
    return n
}

@(private)
passkey_valid :: proc(p:Passkey) -> bool {
    return len(p.id)>0 && len(p.id)<=256 && len(p.public_key)>0 && len(p.public_key)<=2048 && kai.name_valid(p.name)
}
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
user_encode :: proc(u:^User,a:runtime.Allocator,legacy:bool) -> (w:kai.Writer) {
    w=doc_begin(.User,legacy?1:2,a)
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
    if !legacy {
        kai.write_value(&w,u.recovery_hash)
        kai.write_value(&w,u16le(len(u.passkeys)))
        for p in u.passkeys {
            kai.write_sized(&w,string(p.id))
            kai.write_sized(&w,string(p.public_key))
            kai.write_value(&w,u32le(p.sign_count))
            kai.write_sized(&w,p.name)
            kai.write_value(&w,i64le(p.added_at))
        }
    }
    return
}

@(private)
user_decode :: proc(body:[]u8,a:runtime.Allocator,version:u16) -> (u:User,error:Error) {
    r:=kai.Reader{data=body}
    u.id=kai.read_value(&r,kai.Principal_Id)
    u.handle=kai.read_sized(&r)
    u.name=kai.read_sized(&r)
    n:=int(kai.read_value(&r,u16le))
    if u.id=={} || !handle_valid(u.handle) || !kai.name_valid(u.name) || n>DEVICES_MAX {return {},.Corrupt}
    u.devices=make([dynamic]Device,a)
    for _ in 0..<n {
        d:=Device{key=kai.read_value(&r,kai.Key),name=kai.read_sized(&r),added_at=i64(kai.read_value(&r,i64le))}
        flag:=kai.read_value(&r,u8)
        if flag>1 || d.key=={} || !kai.name_valid(d.name) {return {},.Corrupt}
        d.revoked=flag==1
        for held in u.devices {if held.key==d.key {return {},.Corrupt}}
        insert(&u.devices,len(u.devices),d,DEVICES_MAX) or_return
    }
    u.passkeys=make([dynamic]Passkey,a)
    if version>=2 {
        u.recovery_hash=kai.read_value(&r,[32]u8)
        count:=int(kai.read_value(&r,u16le))
        if count>PASSKEYS_MAX {return {},.Corrupt}
        for _ in 0..<count {
            p:=Passkey{transmute([]u8)kai.read_sized(&r),transmute([]u8)kai.read_sized(&r),
                       u32(kai.read_value(&r,u32le)),kai.read_sized(&r),i64(kai.read_value(&r,i64le))}
            if r.short || !passkey_valid(p) {return {},.Corrupt}
            for other in u.passkeys {if string(other.id)==string(p.id) {return {},.Corrupt}}
            insert(&u.passkeys,len(u.passkeys),p,PASSKEYS_MAX) or_return
        }
    }
    if active_credentials(&u)==0 || r.short || r.at!=len(body) {return {},.Corrupt}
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
            at:=-1
            for x,i in u.devices {
                if x.key==d.key {at=i}
            }
            if at<0 {return .Missing}
            if u.devices[at].revoked {return .None}
            if active_credentials(&u)<=1 {return .Last_Admin}
            u.devices[at].revoked=true
        }
        doc:=user_bytes(&u) or_return
        if se:=catalog_commit(b,&c,cv,{.User,([16]u8)(id),v,doc});se!=.Conflict {return se}
    }
    return .Busy
}

user_bytes :: proc(o:^User,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=user_encode(o,allocator,false)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

user_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (o:User,error:Error) {
    held,_:=doc_version(.User,bytes)
    return user_decode(body_of(bytes,.User) or_return,allocator,held)
}

@(private)
user_load :: proc(b:Backing,id:kai.Principal_Id,a:runtime.Allocator) -> (o:User,v:Version,error:Error) {
    data,version:=b.get(b.data,doc_name("user",id),a) or_return
    o=user_of_bytes(data,a) or_return
    if o.id!=id {return {},{},.Corrupt}
    return o,version,.None
}

user_read :: proc(b:Backing,id:kai.Principal_Id,allocator:=context.temp_allocator) -> (o:User,error:Error) {
    _=catalog_read(b) or_return
    o,_=user_load(b,id,allocator) or_return
    return
}

// kai/29 User_Read carries the original device-only document. The recovery
// verifier and WebAuthn material are exclusively server-side.
user_wire_bytes :: proc(o:^User) -> ([]u8,Error) {
    w:=user_encode(o,context.temp_allocator,true)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

user_device_attach_as :: proc(b:Backing,actor:kai.Principal_Id,key:kai.Key,name:string,now:i64) -> Error {
    return user_device_add(b,actor,{key=key,name=name,added_at=now})
}

user_device_revoke_as :: proc(b:Backing,actor:kai.Principal_Id,key:kai.Key,now:i64) -> Error {
    return user_device_revoke(b,actor,key)
}

user_create_passkey :: proc(b:Backing,user:User,p:Passkey,recovery_hash:[32]u8,now:i64,result:^User=nil) -> Error {
    return passkey_change(b,.Create,user,p,now,{},recovery_hash,result)
}

user_passkey_add :: proc(b:Backing,actor:kai.Principal_Id,p:Passkey,now:i64) -> Error {
    return passkey_change(b,.Add,{id=actor},p,now)
}

user_passkey_remove :: proc(b:Backing,actor:kai.Principal_Id,credential_id:[]u8,now:i64) -> Error {
    return passkey_change(b,.Remove,{id=actor},{id=credential_id},now)
}

user_recovery_set :: proc(b:Backing,actor:kai.Principal_Id,recovery_hash:[32]u8,now:i64) -> Error {
    return passkey_change(b,.Rotate,{id=actor},{},now,next=recovery_hash)
}

user_recover_passkey :: proc(b:Backing,handle:string,check:[32]u8,p:Passkey,next:[32]u8,now:i64,result:^User=nil,expected:=kai.Principal_Id{}) -> Error {
    return passkey_change(b,.Recover,{id=expected,handle=handle},p,now,check,next,result)
}

// Re-read both the ownership index and recovery verifier on every CAS retry.
// Recovery replaces lost passkeys, preserving independently paired devices.
@(private)
passkey_change :: proc(b:Backing,op:enum {Create,Add,Remove,Rotate,Recover},user:User,p:Passkey,now:i64,
                       check:=[32]u8{},next:=[32]u8{},result:^User=nil) -> Error {
    if op!=.Recover && user.id=={} {return .Invalid_Argument}
    if (op==.Create || op==.Recover || op==.Rotate) && next=={} {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        c,cv:=catalog_load(b) or_return
        id:=user.id
        if op==.Recover {
            owner,found:=catalog_owner(&c,user.handle)
            if !found || owner.kind!=.User || check=={} {return .Unauthorized}
            id=kai.Principal_Id(owner.id)
            if user.id!={} && user.id!=id {return .Unauthorized}
        }
        u,v,e:=user_load(b,id,context.temp_allocator)
        if op==.Create {
            if e==.None {return .Exists}
            if e!=.Missing {return e}
            if !kai.name_valid(user.name) {return .Invalid_Argument}
            index_handle(&c,user.handle,user_owner(id)) or_return
            u={id=id,handle=user.handle,name=user.name,passkeys=make([dynamic]Passkey,context.temp_allocator)}
        } else {e or_return}
        if op==.Recover {
            held:=check
            if crypto.compare_constant_time(held[:],u.recovery_hash[:])!=1 || next==check {return .Unauthorized}
            for x in u.passkeys {
                if c.passkey_owner[string(x.id)]!=id {return .Corrupt}
                delete_key(&c.passkey_owner,string(x.id))
            }
            clear(&u.passkeys)
        }
        if op==.Remove {
            at:=-1
            for x,i in u.passkeys {if string(x.id)==string(p.id) {at=i}}
            if at<0 {return .Missing}
            if c.passkey_owner[string(p.id)]!=id {return .Corrupt}
            if active_credentials(&u)<=1 {return .Last_Admin}
            ordered_remove(&u.passkeys,at)
            delete_key(&c.passkey_owner,string(p.id))
        } else if op!=.Rotate {
            if !passkey_valid(p) {return .Invalid_Argument}
            if string(p.id) in c.passkey_owner {return .Exists}
            added:=p
            added.added_at=now
            insert(&u.passkeys,len(u.passkeys),added,PASSKEYS_MAX) or_return
            index_passkey(&c,string(p.id),id) or_return
        }
        if next!={} {u.recovery_hash=next}
        doc:=user_bytes(&u) or_return
        if se:=catalog_commit(b,&c,cv,{.User,([16]u8)(id),v,doc});se!=.Conflict {
            if se==.None && result!=nil {result^=u}
            return se
        }
    }
    return .Busy
}
