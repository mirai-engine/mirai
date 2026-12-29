package kai

import "base:runtime"
import "core:crypto"
import "core:os"
import "core:strings"
import "core:time"
import "kai:std/base"
import "kai:store"

// The device seed is owner-only. Local refs under MACHINE_NAMESPACE hold the
// profile and the state kept by kai/remote.

IDENTITY_FILE :: "identity" // the seed of this device's signing key
MACHINE_NAMESPACE :: "kai-machine"
PROFILE_NAME :: "profile"
NOTE_TEXTS_MAX :: 16

OFFICIAL_HOST :: "kai.mirai.net.ar"
OFFICIAL_SERVER :: OFFICIAL_HOST + ":7350#" +
    "ab3ad5174c835656c12ae51003928be0adcc1df2dc5d34ba2a9208382f9bf234"

// The Kai server a machine asks when it names none: SERVER_ENV
// (host:port#key) when set, otherwise OFFICIAL_SERVER.
default_server :: proc(allocator:=context.temp_allocator) -> string {
    env,set:=os.lookup_env(SERVER_ENV,context.temp_allocator)
    text:=strings.trim_space(env) if set else ""
    if text=="" {text=OFFICIAL_SERVER}
    copied,e:=strings.clone(text,allocator)
    return e==nil?copied:""
}

// The default store when no --store is given.
store_root :: proc(allocator:=context.allocator) -> string {return store.default_root(allocator)}

// A few short texts this machine keeps for itself under a MACHINE_NAMESPACE
// ref, committed: its profile.
note_set :: proc(s:^store.Store,name:string,texts:[]string) -> Error {
    if len(texts)>NOTE_TEXTS_MAX {return .Too_Large}
    w:=writer_make(context.temp_allocator)
    write_value(&w,u8(len(texts)))
    for x in texts {
        if len(x)>255 {return .Invalid_Argument}
        write_value(&w,u8(len(x)))
        write_string(&w,x)
    }
    if w.failed {return .Out_Of_Memory}
    address:=object_put(s,.Note,w.data[:]) or_return
    if e:=store.ref_set(s,MACHINE_NAMESPACE,name,address);e!=.None {return store_error(e)}
    return store_error(store.commit(s))
}

note_get :: proc(s:^store.Store,name:string,out:^[dynamic]string) -> Error {
    address,e:=store.ref_get(s,MACHINE_NAMESPACE,name)
    if e!=.None {return store_error(e)}
    bytes:=object_get(s,address,.Note,context.temp_allocator) or_return
    r:=Reader{data=bytes}
    count:=int(read_value(&r,u8))
    for _ in 0..<min(count,NOTE_TEXTS_MAX) {append(out,tail_string(&r))}
    if r.short {
        clear(out)
        return .Corrupt
    }
    return .None
}

machine_identity :: proc(s:^store.Store) -> (identity:Identity,error:Error) {
    seed:[32]u8
    defer crypto.zero_explicit(&seed,32)
    machine_secret(s,IDENTITY_FILE,seed[:]) or_return
    identity.seed=seed
    if !identity_derive(&identity) {return {},.Corrupt}
    return identity,.None
}

// The default store keeps device files beside the store.
// Other roots keep their own secrets inside the store.
machine_secret :: proc(s:^store.Store,name:string,out:[]u8) -> Error {
    root:=s.root
    normalized :: proc(path:string) -> string {
        clean,_:=strings.replace_all(path,"\\","/",context.temp_allocator)
        return strings.trim_right(clean,"/")
    }
    if def:=normalized(store.default_root(context.temp_allocator));def!="" && normalized(root)==def {
        root=strings.trim_suffix(def,"/store")
        if !os.exists(root) {
            if e:=os.make_directory_all(root,{.Read_User,.Write_User,.Execute_User});e!=nil {return .Io}
        }
    }
    path,e:=strings.concatenate({root,"/",name},context.temp_allocator)
    if e!=nil {return .Out_Of_Memory}
    return secret_file(path,out)
}

// The secret bytes of file, as many as out holds, random and owner-only the
// first time: only a file that is not there is made, never one that does not
// read now (no right, no handle left). The file is made exclusively, so of
// two processes that make it at once one writes it and the other reads it,
// once whole: a file short for longer than SECRET_WRITE_SECONDS is corrupt.
secret_file :: proc(file:string,out:[]u8) -> Error {
    started:=time.tick_now()
    for {
        e:=secret_read(file,out)
        #partial switch e {
        case .None: return .None
        case .Missing:
            f,oe:=os.open(file,{.Write,.Create,.Excl},{.Read_User,.Write_User})
            if oe==nil {
                crypto.rand_bytes(out)
                n,we:=os.write(f,out)
                se:=os.sync(f)
                os.close(f)
                // Its name outlives a power cut with it: a server that lost its key would be another to every machine.
                folder:=file[:max(strings.last_index_any(file,"/\\"),0)]
                if we==nil && se==nil && n==len(out) && base.folder_sync(folder!=""?folder:".") {return .None}
                os.remove(file)
                return .Io
            }
            if general,is_general:=oe.(os.General_Error);!is_general || general!=.Exist {return .Io}
        case .Corrupt:
        case: return e
        }
        if time.tick_since(started)>SECRET_WRITE_SECONDS*time.Second {return .Corrupt}
        time.sleep(10*time.Millisecond)
    }
}

SECRET_WRITE_SECONDS :: 2

// The bytes of file into out: Missing when it is not there, Corrupt when it
// holds another count of bytes.
@(private)
secret_read :: proc(file:string,out:[]u8) -> Error {
    bytes,e:=os.read_entire_file(file,context.temp_allocator)
    if e!=nil {
        if general,is_general:=e.(os.General_Error);is_general && general==.Not_Exist {return .Missing}
        return .Io
    }
    defer crypto.zero_explicit(raw_data(bytes),len(bytes))
    if len(bytes)!=len(out) {return .Corrupt}
    copy(out,bytes)
    return .None
}

// --- base32, lowercase, no padding ---

@(private="file")
BASE32 :: [32]u8{'a','b','c','d','e','f','g','h','i','j','k','l','m','n','o','p','q','r','s','t','u','v','w','x','y','z','2','3','4','5','6','7'}

// In the temp allocator.
base32_encode :: proc(data:[]u8) -> string {
    table:=BASE32
    out:=make([dynamic]u8,0,(len(data)*8+4)/5,context.temp_allocator)
    bits,value:=uint(0),u32(0)
    for b in data {
        value=value<<8|u32(b)
        bits+=8
        for bits>=5 {
            bits-=5
            append(&out,table[(value>>bits)&31])
        }
    }
    if bits>0 {append(&out,table[(value<<(5-bits))&31])}
    return string(out[:])
}

// In the temp allocator; ok false for a letter that is none of its alphabet.
base32_decode :: proc(text:string) -> (data:[]u8,ok:bool) {
    out:=make([dynamic]u8,0,len(text)*5/8,context.temp_allocator)
    bits,value:=uint(0),u32(0)
    for c in transmute([]u8)text {
        x:=c|0x20 if c>='A' && c<='Z' else c
        d:=x>='a' && x<='z'?int(x-'a'):x>='2' && x<='7'?int(x-'2')+26:-1
        if d<0 {return nil,false}
        value=value<<5|u32(d)
        bits+=5
        if bits>=8 {
            bits-=8
            append(&out,u8(value>>bits))
        }
    }
    return out[:],true
}

// What a thread frees as it ends: its temp allocator.
thread_end :: proc() {
    runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
}
