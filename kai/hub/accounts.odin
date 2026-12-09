package hub

import "core:crypto"
import "core:crypto/argon2id"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:store"

// The web accounts of a server: a name a member set from its device
// (kai.Msg.Web_Login), the Argon2id of its password and that device's key,
// under ACCOUNT_NAMESPACE refs of the server's own store. A name belongs to
// the device that set it first; setting it again from that device changes the
// password and ends the device's sessions. An account sees what its device's
// role in each org lets it see, read again on every page. A session is a
// random token in a cookie, kept in memory: a restart signs everyone out. At
// most DERIVATIONS_MAX passwords derive at once, so a crowd of sign-ins does
// not take the server's memory.

ACCOUNT_NAMESPACE :: "kai-web"
ACCOUNT_MAGIC :: "kai-web-1"
PASSWORD_MIN :: 8
PASSWORD_MAX :: 256
SALT_BYTES :: 16
HASH_BYTES :: 32
ARGON2ID :: argon2id.Parameters{memory_size=19*1024,passes=2,parallelism=1} // OWASP
SESSION_HOURS :: 24*14
SESSIONS_MAX :: 4096
DERIVATIONS_MAX :: 4   // Argon2id derivations at once, each of ARGON2ID's memory

Web_Session :: struct {
    key:kai.Key,  // the device it signs in as
    name:[kai.NAME_MAX]u8,
    name_len:int,
    expires:i64,  // ns
}

@(private)
Account :: struct #packed {
    magic:[len(ACCOUNT_MAGIC)]u8,
    salt:[SALT_BYTES]u8,
    hash:[HASH_BYTES]u8,
    key:kai.Key,
}

// Whether name is an account name: 1 to 64 of a-z, 0-9, '.', '_' and '-'.
account_name_valid :: proc(name:string) -> bool {
    if len(name)==0 || len(name)>kai.NAME_MAX {return false}
    for c in transmute([]u8)name {
        switch c {
        case 'a'..='z','0'..='9','.','_','-':
        case: return false
        }
    }
    return true
}

// Sets the web sign-in of the device key, which its caller found a member of
// an org of the server, and ends the device's sessions; why says what to do
// when it is refused.
account_set :: proc(sv:^Server,key:kai.Key,name,password:string) -> (refusal:kai.Refusal,why:string) {
    w:=&sv.web
    if !account_name_valid(name) || len(password)<PASSWORD_MIN || len(password)>PASSWORD_MAX {
        return .Invalid,"a name has 1 to 64 of a-z, 0-9, '.', '_' and '-', and a password 8 to 256 bytes"
    }
    taken :: "that name is another device's: choose another"
    sync.mutex_lock(&w.lock)
    held,found:=account_get(sv,name)
    sync.mutex_unlock(&w.lock)
    if found && held.key!=key {return .Exists,taken}
    a:Account
    copy(a.magic[:],ACCOUNT_MAGIC)
    crypto.rand_bytes(a.salt[:])
    a.key=key
    derived,busy:=derive(sv,password,a.salt[:],a.hash[:])
    if busy {return .Busy,"the server derives as many passwords as it may: try again in a moment"}
    failed :: "the server could not keep the sign-in: check its disk and memory"
    if !derived {return .Failed,failed}
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    // Another device may have taken the name while this one derived.
    if held,found=account_get(sv,name);found && held.key!=key {return .Exists,taken}
    bytes:=transmute([size_of(Account)]u8)a
    address,e:=store.put(&sv.s,bytes[:])
    if e!=.None || store.ref_set(&sv.s,ACCOUNT_NAMESPACE,name,address)!=.None || store.commit(&sv.s)!=.None {return .Failed,failed}
    for t,session in w.sessions {
        if session.key==key {delete_key(&w.sessions,t)}
    }
    return .None,""
}

// Argon2id of password into hash; busy when DERIVATIONS_MAX already run.
@(private)
derive :: proc(sv:^Server,password:string,salt,hash:[]u8) -> (ok,busy:bool) {
    w:=&sv.web
    sync.mutex_lock(&w.lock)
    busy=w.derivations>=DERIVATIONS_MAX
    if !busy {w.derivations+=1}
    sync.mutex_unlock(&w.lock)
    if busy {return}
    parameters:=ARGON2ID
    ok=argon2id.derive(&parameters,transmute([]u8)password,salt,hash)==nil
    sync.mutex_lock(&w.lock)
    w.derivations-=1
    sync.mutex_unlock(&w.lock)
    return
}

// Under the web view's lock.
@(private)
account_get :: proc(sv:^Server,name:string) -> (a:Account,ok:bool) {
    address,e:=store.ref_get(&sv.s,ACCOUNT_NAMESPACE,name)
    if e!=.None {return}
    o,oe:=store.object_open(&sv.s,address)
    if oe!=.None {return}
    defer store.object_close(&o)
    if store.object_size(&o)!=size_of(Account) {return}
    bytes:[size_of(Account)]u8
    if store.object_read(&o,0,bytes[:])!=.None {return}
    a=transmute(Account)bytes
    return a,string(a.magic[:])==ACCOUNT_MAGIC
}

Sign_In :: enum u8 {
    Refused, // no such name, or another password
    Signed,
    Busy,    // DERIVATIONS_MAX passwords derive already: try again in a moment
}

// Signs name in: a new session's token when the password holds. Past
// SESSIONS_MAX sessions the oldest ends.
sign_in :: proc(sv:^Server,name,password:string) -> (token:[32]u8,result:Sign_In) {
    w:=&sv.web
    if !account_name_valid(name) || len(password)>PASSWORD_MAX {return}
    sync.mutex_lock(&w.lock)
    a,found:=account_get(sv,name)
    sync.mutex_unlock(&w.lock)
    if !found {
        // As slow as a wrong password, so a name does not tell whether it is taken.
        a.salt={}
    }
    hash:[HASH_BYTES]u8
    derived,busy:=derive(sv,password,a.salt[:],hash[:])
    if busy {return {},.Busy}
    if !derived || !found || crypto.compare_constant_time(hash[:],a.hash[:])!=1 {return}
    crypto.rand_bytes(token[:])
    session:=Web_Session{key=a.key,expires=time.now()._nsec+i64(SESSION_HOURS)*i64(time.Hour)}
    session.name_len=copy(session.name[:],name)
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    if w.sessions==nil {w.sessions=make(map[[32]u8]Web_Session,sv.allocator)}
    now:=time.now()._nsec
    for t,s in w.sessions {
        if s.expires<now {delete_key(&w.sessions,t)}
    }
    if len(w.sessions)>=SESSIONS_MAX {
        oldest:[32]u8
        expires:=max(i64)
        for t,s in w.sessions {
            if s.expires<expires {oldest,expires=t,s.expires}
        }
        delete_key(&w.sessions,oldest)
    }
    if _,e:=map_insert(&w.sessions,token,session);e!=nil {return {},.Refused}
    return token,.Signed
}

sign_out :: proc(sv:^Server,token:[32]u8) {
    sync.mutex_lock(&sv.web.lock)
    defer sync.mutex_unlock(&sv.web.lock)
    delete_key(&sv.web.sessions,token)
}

// The session of the request's cookie; ok false when it signed in as nobody.
signed_in :: proc(sv:^Server,r:^Request) -> (s:Web_Session,token:[32]u8,ok:bool) {
    cookies,found:=request_header(r,"cookie")
    if !found {return}
    for part in strings.split_iterator(&cookies,";") {
        c:=strings.trim_space(part)
        if !strings.has_prefix(c,"kai=") || !kai.hex_parse(c[4:],token[:]) {continue}
        sync.mutex_lock(&sv.web.lock)
        defer sync.mutex_unlock(&sv.web.lock)
        held,known:=sv.web.sessions[token]
        if !known || held.expires<time.now()._nsec {return}
        return held,token,true
    }
    return
}
