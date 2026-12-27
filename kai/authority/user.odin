package authority

import "base:runtime"
import "core:crypto"
import "core:strings"
import "mirai:kai"

Device :: struct {key:kai.Key,name:string,added_at:i64,revoked:bool}
Passkey :: struct {id,public_key:[]u8,sign_count:u32,name:string,added_at:i64}
PASSKEYS_MAX :: 32
User :: struct {
    id:kai.Principal_Id,
    handle,name:string,
    devices:[dynamic]Device,
    passkeys:[dynamic]Passkey,
    recovery_hash,google:[32]u8,
}

// What of a user leaves the server: everything its own machines may keep, and
// no verifier or key material. A secret added to User stays out of here.
User_Public :: struct {
    id:kai.Principal_Id,
    handle,name:string,
    devices:[dynamic]Device,
    passkeys:[dynamic]Passkey_Public,
}
Passkey_Public :: struct {id:[]u8,name:string,added_at:i64}

@(private)
active_credentials :: proc(u:^User,count_google:bool) -> int {
    n:=len(u.passkeys)+int(count_google && u.google!={})
    for d in u.devices {if !d.revoked {n+=1}}
    return n
}

@(private)
passkey_valid :: proc(p:Passkey) -> bool {
    return len(p.id)>0 && len(p.id)<=256 && len(p.public_key)>0 && len(p.public_key)<=2048 && kai.name_valid(p.name)
}
DEVICES_MAX :: 256

HANDLE_MIN :: 3
HANDLE_MAX :: 24
HANDLE_RULE :: "a handle has 3 to 24 letters, digits, '-' or '_', starts with a letter and is not a reserved word"

// Whether handle is written as one: ASCII, a letter first. Case is kept for
// display and never tells two handles apart.
handle_formed :: proc(handle:string) -> bool {
    if len(handle)<HANDLE_MIN || len(handle)>HANDLE_MAX {return false}
    for c,i in transmute([]u8)handle {
        switch c {
        case 'a'..='z','A'..='Z':
        case '0'..='9','-','_': if i==0 {return false}
        case: return false
        }
    }
    return true
}

// Whether a user or a team may take handle. Reserved words bind who takes one
// now: a document is read by its form alone, so a word reserved later leaves
// every catalog readable.
handle_valid :: proc(handle:string) -> bool {
    if !handle_formed(handle) {return false}
    switch strings.to_lower(handle,context.temp_allocator) {
    case "admin","root","system","mirai","kai","guest","support","staff","official","help",
         "api","www","play","games","mod","moderator","security": return false
    }
    return true
}

@(private)
user_encode :: proc(u:^User,a:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.User,a)
    identity_write(&w,u.id,u.handle,u.name,u.devices[:])
    kai.write_value(&w,u.recovery_hash)
    // 0xffff cannot be a passkey count. Unlinked v2 documents stay byte-identical.
    if u.google!={} {
        kai.write_value(&w,u16le(0xffff))
        kai.write_value(&w,u.google)
    }
    kai.write_value(&w,u16le(len(u.passkeys)))
    for p in u.passkeys {
        kai.write_sized(&w,string(p.id))
        kai.write_sized(&w,string(p.public_key))
        kai.write_value(&w,u32le(p.sign_count))
        kai.write_sized(&w,p.name)
        kai.write_value(&w,i64le(p.added_at))
    }
    return
}

// What a user's document and its public form both begin with.
@(private)
identity_write :: proc(w:^kai.Writer,id:kai.Principal_Id,handle,name:string,devices:[]Device) {
    kai.write_value(w,id)
    kai.write_sized(w,handle)
    kai.write_sized(w,name)
    kai.write_value(w,u16le(len(devices)))
    for d in devices {
        kai.write_value(w,d.key)
        kai.write_sized(w,d.name)
        kai.write_value(w,i64le(d.added_at))
        kai.write_value(w,u8(d.revoked))
    }
}

@(private)
identity_read :: proc(r:^kai.Reader,a:runtime.Allocator) -> (id:kai.Principal_Id,handle,name:string,devices:[dynamic]Device,error:Error) {
    id=kai.read_value(r,kai.Principal_Id)
    handle=kai.read_sized(r)
    name=kai.read_sized(r)
    n:=int(kai.read_value(r,u16le))
    if id=={} || !handle_formed(handle) || !kai.name_valid(name) || n>DEVICES_MAX {error=.Corrupt;return}
    devices=make([dynamic]Device,a)
    for _ in 0..<n {
        d:=Device{key=kai.read_value(r,kai.Key),name=kai.read_sized(r),added_at=i64(kai.read_value(r,i64le))}
        flag:=kai.read_value(r,u8)
        if flag>1 || d.key=={} || !kai.name_valid(d.name) {error=.Corrupt;return}
        d.revoked=flag==1
        for held in devices {if held.key==d.key {error=.Corrupt;return}}
        insert(&devices,len(devices),d,DEVICES_MAX) or_return
    }
    return
}

@(private)
user_decode :: proc(body:[]u8,a:runtime.Allocator) -> (u:User,error:Error) {
    r:=kai.Reader{data=body}
    u.id,u.handle,u.name,u.devices=identity_read(&r,a) or_return
    u.passkeys=make([dynamic]Passkey,a)
    u.recovery_hash=kai.read_value(&r,[32]u8)
    count:=int(kai.read_value(&r,u16le))
    if count==0xffff {
        u.google=kai.read_value(&r,[32]u8)
        if u.google=={} {return {},.Corrupt}
        count=int(kai.read_value(&r,u16le))
    }
    if count>PASSKEYS_MAX {return {},.Corrupt}
    for _ in 0..<count {
        p:=Passkey{transmute([]u8)kai.read_sized(&r),transmute([]u8)kai.read_sized(&r),
                   u32(kai.read_value(&r,u32le)),kai.read_sized(&r),i64(kai.read_value(&r,i64le))}
        if r.short || !passkey_valid(p) {return {},.Corrupt}
        for other in u.passkeys {if string(other.id)==string(p.id) {return {},.Corrupt}}
        insert(&u.passkeys,len(u.passkeys),p,PASSKEYS_MAX) or_return
    }
    if active_credentials(&u,true)==0 || r.short || r.at!=len(body) {return {},.Corrupt}
    return
}

// A revoked binding stays the key's own. State that does not read, and a key
// whose user does not list it, fail closed.
device_lookup :: proc(b:Backing,key:kai.Key) -> (user:kai.Principal_Id,revoked:bool) {
    if key=={} {return}
    c,e:=catalog_read(b)
    if e!=.None {return {},true}
    for x in c.devices {
        if x.key!=key {continue}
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

// recovery is the hash of the code that recovers the account, zero for none.
user_create :: proc(b:Backing,id:kai.Principal_Id,handle,name:string,first:Device,recovery:=[32]u8{}) -> Error {
    return user_change(b,id,.Create,first,handle,name,recovery)
}

user_device_add :: proc(b:Backing,id:kai.Principal_Id,d:Device) -> Error {
    return user_change(b,id,.Add,d,"","")
}

user_device_revoke :: proc(b:Backing,id:kai.Principal_Id,key:kai.Key,count_google:=false) -> Error {
    return user_change(b,id,.Revoke,{key=key},"","",count_google=count_google)
}

user_profile :: proc(b:Backing,id:kai.Principal_Id,key:kai.Key,name,device:string) -> Error {
    return user_change(b,id,.Profile,{key=key,name=device},"",name)
}

@(private)
user_change :: proc(b:Backing,id:kai.Principal_Id,op:enum {Create,Add,Revoke,Profile},d:Device,handle,name:string,recovery:=[32]u8{},count_google:=false) -> Error {
    if id=={} {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        c,cv:=catalog_load(b) or_return
        u,v,e:=user_load(b,id,context.temp_allocator)
        if op==.Create {
            if e==.None {return .Exists}
            if e!=.Missing {return e}
            if !kai.name_valid(name) {return .Invalid_Argument}
            index_handle(&c,handle,user_owner(id)) or_return
            u={id=id,handle=handle,name=name,devices=make([dynamic]Device,context.temp_allocator),recovery_hash=recovery}
        } else {e or_return}
        if op==.Create || op==.Add {
            if d.key=={} || !kai.name_valid(d.name) || d.revoked {return .Invalid_Argument}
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
            if active_credentials(&u,count_google)<=1 {return .Last_Admin}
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

user_public :: proc(u:^User,allocator:=context.temp_allocator) -> (o:User_Public,error:Error) {
    o={id=u.id,handle=u.handle,name=u.name,devices=u.devices}
    o.passkeys=make([dynamic]Passkey_Public,allocator)
    for p in u.passkeys {
        if _,e:=append(&o.passkeys,Passkey_Public{p.id,p.name,p.added_at});e!=nil {return {},.Out_Of_Memory}
    }
    return
}

// The public form as User_Read answers with it and a machine caches it. The
// protocol names its version: it has no header of its own.
user_public_bytes :: proc(o:^User_Public,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=kai.writer_make(allocator)
    identity_write(&w,o.id,o.handle,o.name,o.devices[:])
    kai.write_value(&w,u16le(len(o.passkeys)))
    for p in o.passkeys {
        kai.write_sized(&w,string(p.id))
        kai.write_sized(&w,p.name)
        kai.write_value(&w,i64le(p.added_at))
    }
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

// Its texts stay in bytes.
user_public_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (o:User_Public,error:Error) {
    r:=kai.Reader{data=bytes}
    o.id,o.handle,o.name,o.devices=identity_read(&r,allocator) or_return
    n:=int(kai.read_value(&r,u16le))
    if n>PASSKEYS_MAX {return {},.Corrupt}
    o.passkeys=make([dynamic]Passkey_Public,allocator)
    for _ in 0..<n {
        p:=Passkey_Public{transmute([]u8)kai.read_sized(&r),kai.read_sized(&r),i64(kai.read_value(&r,i64le))}
        if r.short || len(p.id)<1 || len(p.id)>256 || !kai.name_valid(p.name) {return {},.Corrupt}
        insert(&o.passkeys,len(o.passkeys),p,PASSKEYS_MAX) or_return
    }
    if r.short || r.at!=len(bytes) {return {},.Corrupt}
    return
}

// The users of ids, in their order, over one read of the catalog. An id of
// nobody leaves a zero one in its place.
users_read :: proc(b:Backing,ids:[]kai.Principal_Id,allocator:=context.temp_allocator) -> (users:[]User_Public,error:Error) {
    _=catalog_read(b) or_return
    me:runtime.Allocator_Error
    if users,me=make([]User_Public,len(ids),allocator);me!=nil {return nil,.Out_Of_Memory}
    for id,i in ids {
        u,_,e:=user_load(b,id,allocator)
        if e==.Missing {continue}
        if e!=.None {return nil,e}
        users[i]=user_public(&u,allocator) or_return
    }
    return
}

user_device_attach_as :: proc(b:Backing,actor:kai.Principal_Id,key:kai.Key,name:string,now:i64) -> Error {
    return user_device_add(b,actor,{key=key,name=name,added_at=now})
}

user_device_revoke_as :: proc(b:Backing,actor:kai.Principal_Id,key:kai.Key,now:i64,count_google:=false) -> Error {
    return user_device_revoke(b,actor,key,count_google)
}

user_create_passkey :: proc(b:Backing,user:User,p:Passkey,recovery_hash:[32]u8,now:i64,result:^User=nil) -> Error {
    return passkey_change(b,.Create,user,p,now,{},recovery_hash,result)
}

user_passkey_add :: proc(b:Backing,actor:kai.Principal_Id,p:Passkey,now:i64) -> Error {
    return passkey_change(b,.Add,{id=actor},p,now)
}

user_passkey_remove :: proc(b:Backing,actor:kai.Principal_Id,credential_id:[]u8,now:i64,count_google:=false) -> Error {
    return passkey_change(b,.Remove,{id=actor},{id=credential_id},now,count_google=count_google)
}

user_recovery_set :: proc(b:Backing,actor:kai.Principal_Id,recovery_hash:[32]u8,now:i64) -> Error {
    return passkey_change(b,.Rotate,{id=actor},{},now,next=recovery_hash)
}

user_recover_passkey :: proc(b:Backing,handle:string,check:[32]u8,p:Passkey,next:[32]u8,now:i64,result:^User=nil,expected:=kai.Principal_Id{}) -> Error {
    return passkey_change(b,.Recover,{id=expected,handle=handle},p,now,check,next,result)
}

// Re-read both the ownership index and recovery verifier on every CAS retry.
// Recovery replaces lost passkeys and removes Google, preserving independently paired devices.
@(private)
passkey_change :: proc(b:Backing,op:enum {Create,Add,Remove,Rotate,Recover},user:User,p:Passkey,now:i64,
                       check:=[32]u8{},next:=[32]u8{},result:^User=nil,count_google:=false) -> Error {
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
            if u.google!={} {google_clear(&c,&u) or_return}
        }
        if op==.Remove {
            at:=-1
            for x,i in u.passkeys {if string(x.id)==string(p.id) {at=i}}
            if at<0 {return .Missing}
            if c.passkey_owner[string(p.id)]!=id {return .Corrupt}
            if active_credentials(&u,count_google)<=1 {return .Last_Admin}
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

user_create_google :: proc(b:Backing,handle,name:string,google_hash:[32]u8) -> (user:User,error:Error) {
    user={id=kai.random_id(kai.Principal_Id),handle=handle,name=name,google=google_hash}
    if !kai.name_valid(name) || google_hash=={} {return {},.Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        c,cv:=catalog_load(b) or_return
        if google_hash in c.google_owner {return {},.Exists}
        index_handle(&c,handle,user_owner(user.id)) or_return
        if _,e:=map_insert(&c.google_owner,google_hash,user.id);e!=nil {return {},.Out_Of_Memory}
        doc:=user_bytes(&user) or_return
        if e:=catalog_commit(b,&c,cv,{.User,([16]u8)(user.id),{},doc});e!=.Conflict {return user,e}
    }
    return {},.Busy
}

@(private)
google_clear :: proc(c:^Catalog,u:^User) -> Error {
    if c.google_owner[u.google]!=u.id {return .Corrupt}
    delete_key(&c.google_owner,u.google)
    u.google={}
    return .None
}

user_google_link :: proc(b:Backing,id:kai.Principal_Id,google_hash:[32]u8) -> Error {
    if google_hash=={} {return .Invalid_Argument}
    return google_change(b,id,google_hash)
}

user_google_unlink :: proc(b:Backing,id:kai.Principal_Id) -> Error {
    return google_change(b,id,{})
}

@(private)
google_change :: proc(b:Backing,id:kai.Principal_Id,digest:[32]u8) -> Error {
    if id=={} {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        c,cv:=catalog_load(b) or_return
        u,v:=user_load(b,id,context.temp_allocator) or_return
        if digest=={} {
            if u.google=={} {return .Missing}
            if active_credentials(&u,true)<=1 {return .Last_Admin}
            google_clear(&c,&u) or_return
        } else {
            if u.google==digest && c.google_owner[digest]==id {return .None}
            if u.google!={} || digest in c.google_owner {return .Exists}
            if _,e:=map_insert(&c.google_owner,digest,id);e!=nil {return .Out_Of_Memory}
            u.google=digest
        }
        doc:=user_bytes(&u) or_return
        if e:=catalog_commit(b,&c,cv,{.User,([16]u8)(id),v,doc});e!=.Conflict {return e}
    }
    return .Busy
}
