package service

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:std/blake3"
import "mirai:std/base"
import "mirai:store"

@(private)
Release_Upload :: struct {key:Object_Key,size:i64}

@(private)
Stage_Usage :: struct {bytes:i64,files:int}

@(private)
stage_room :: proc(se:^Release_Caller,account:kai.Principal_Id,extra:i64,create:bool) -> kai.Refusal {
    usage:=se.service.staged[account]
    se.over=extra>release_pending_max(se.service)-usage.bytes || create && usage.files>=256
    return se.over?.Full:.None
}

@(private)
release_room :: proc(se:^Release_Caller,additional:i64) -> kai.Refusal {
    sv:=se.service
    if sv.release_used<0 {
        used,e:=hub.blobs_used(&sv.blobs)
        clear(&sv.staged)
        partial,pe:=staging_scan(sv)
        if e!=.None || pe!=.None || used<0 || used>max(i64)-partial {return .Failed}
        sv.release_used=used+partial
    }
    if additional>sv.config.release_quota-sv.release_used {
        // What was let go takes room until a sweep. A full server does not wait for it.
        if sv.reclaimed!={} && time.tick_since(sv.reclaimed)<10*time.Minute {return .Full}
        sv.reclaimed=time.tick_now()
        hub.blobs_reclaim(sv)
        sv.release_used=-1
        return release_room(se,additional)
    }
    if additional==0 {return .None}
    // What is staged is on this disk wherever the sealed objects are kept.
    room,refusal:=hub.disk_room(sv)
    if refusal==.None && u64(additional)>room {refusal=.Full}
    se.disk_full=refusal==.Full
    return refusal
}

// Only the staging files are mutable. Serialize their offsets and quota
// accounting across connections, then release the lock before sending a reply.
@(private)
release_upload :: proc(se:^Release_Caller,kind:online.Msg,r:^kai.Reader,account:kai.Principal_Id,named:Named) -> (
    body:[]u8,refusal:kai.Refusal,
) {
    sv:=se.service
    sync.mutex_lock(&sv.release_lock)
    defer sync.mutex_unlock(&sv.release_lock)
    if kind==.Release_Upload_Begin {
        se.release={}
        key:=Object_Key{account,kai.read_value(r,store.Hash)}
        size:=i64(kai.read_value(r,i64le))
        if !hub.whole(r) || key.digest=={} || size<=0 {return nil,.Invalid}
        offset,e:=object_head(sv,key)
        sealed:=e==.None
        if sealed {
            if offset!=size {return nil,.Invalid}
        } else {
            if e!=.Missing {return nil,.Failed}
            offset,e=hub.object_stat(staging_path(sv,key))
            if e!=.None && e!=.Missing {return nil,.Failed}
            if offset>size {return nil,.Invalid}
            release_pending_room(se,account,named,size) or_return
            release_room(se,size-offset) or_return
            stage_room(se,account,size-offset,e==.Missing) or_return
            se.release={key=key,size=size}
        }
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,i64le(offset))
        kai.write_value(&w,u8(sealed))
        if w.failed {return nil,.Failed}
        return w.data[:],.None
    }
    u:=&se.release
    if u.size<=0 {return nil,.Invalid}
    if sv.sealing[u.key] {return nil,.Busy}
    path:=staging_path(sv,u.key)
    if kind==.Release_Upload_Chunk {
        offset:=i64(kai.read_value(r,i64le))
        bytes:=r.data[r.at:]
        n:=i64(len(bytes))
        if r.short || n<=0 || n>online.RELEASE_CHUNK || offset<0 || offset>u.size-n {
            return nil,.Invalid
        }
        return nil,release_append(se,offset,bytes)
    }
    if !hub.whole(r) {return nil,.Invalid}
    if at,e:=hub.object_stat(path);e!=.None || at!=u.size {return nil,.Stale}
    defer se.release={}
    release_room(se,0) or_return
    sv.sealing[u.key]=true
    sync.mutex_unlock(&sv.release_lock)
    verified:=object_verify(sv,u.key,u.size,path)
    kept:=kai.Error.None
    if verified==.None {kept=object_seal(sv,u.key,path)}
    sync.mutex_lock(&sv.release_lock)
    delete_key(&sv.sealing,u.key)
    sv.release_used=-1 // counted again: what it shares with other packages takes no room
    if verified==.Corrupt {return nil,os.remove(path)==nil?.Invalid:.Failed}
    if verified!=.None || kept!=.None {return nil,.Failed}
    return nil,.None
}

// Adds bytes at offset, where the current upload has come to. The release lock is held.
@(private)
release_append :: proc(se:^Release_Caller,offset:i64,bytes:[]u8) -> kai.Refusal {
    sv,u,n:=se.service,&se.release,i64(len(bytes))
    if _,e:=object_head(sv,u.key);e!=.Missing {return .Stale}
    release_room(se,n) or_return
    path:=staging_path(sv,u.key)
    actual,stat:=hub.object_stat(path)
    if stat!=.Missing && stat!=.None {return .Failed}
    if offset!=actual {return .Stale}
    stage_room(se,u.key.owner,n,stat==.Missing) or_return
    dir:=staging_dir(sv)
    if !os.is_dir(dir) && os.make_directory_all(dir)!=nil {return .Failed}
    f,e:=os.open(path,{.Write,.Create},{.Read_User,.Write_User})
    if e!=nil {return .Failed}
    defer os.close(f)
    written,we:=os.write_at(f,bytes,offset)
    if we!=nil || written!=len(bytes) {sv.release_used=-1;return .Failed}
    sv.release_used+=n
    usage:=sv.staged[u.key.owner]
    usage.bytes+=n
    if stat==.Missing {usage.files+=1}
    sv.staged[u.key.owner]=usage
    return .None
}

// Continues the current upload with a range of another package of the account.
// Bytes that are not there, or are others than the publisher says, are not
// copied: the publisher sends its own.
@(private)
release_copy :: proc(se:^Release_Caller,r:^kai.Reader) -> (copied:bool,refusal:kai.Refusal) {
    sv,u:=se.service,&se.release
    source:=kai.read_value(r,store.Hash)
    from:=i64(kai.read_value(r,i64le))
    offset:=i64(kai.read_value(r,i64le))
    size:=i64(kai.read_value(r,u32le))
    digest:=kai.read_value(r,store.Hash)
    if !hub.whole(r) || u.size<=0 || size<=0 || size>online.RELEASE_COPY || from<0 ||
       offset<0 || offset>u.size-size {return false,.Invalid}
    bytes,me:=make([]u8,int(size))
    if me!=nil {return false,.Failed}
    defer delete(bytes)
    if object_get(sv,{u.key.owner,source},from,bytes)!=.None ||
       store.address_of_bytes(bytes)!=digest {return false,.None}
    sync.mutex_lock(&sv.release_lock)
    defer sync.mutex_unlock(&sv.release_lock)
    if sv.sealing[u.key] {return false,.Busy}
    release_append(se,offset,bytes) or_return
    return true,.None
}

// Whether the server holds the packages of m, each checked whole as it was sealed.
@(private)
release_held :: proc(sv:^Service,m:^online.Release_Manifest) -> authority.Error {
    for &a in m.artifacts[:m.artifact_count] {
        size,e:=object_head(sv,{m.publisher,a.digest})
        if e!=.None {return e==.Missing?.Missing:.Io}
        if size!=i64(a.size) {return .Invalid_Argument}
    }
    return .None
}

@(private)
release_commit :: proc(se:^Release_Caller,account:kai.Principal_Id,m:^online.Release_Manifest) -> (why:string,error:authority.Error) {
    sv:=se.service
    b:=sv.backing
    if m.publisher!=account {return "",.Unauthorized}
    // An exact retry must not move the head, even following a rollback.
    old,oe:=release_get(b,m.game_id,se.key,m.release_id,write=true)
    if oe==.None {
        if old.manifest!=m^ {return "",.Exists}
        return "",release_held(sv,m)
    }
    if oe!=.Missing {return "",oe}
    files:[2][]u8
    for path,k in ([2]string{online.RELEASE_COVER,online.RELEASE_ABOUT}) {
        for &a in m.artifacts[:m.artifact_count] {
            if files[k]==nil {files[k]=object_catalog_file(sv,{account,a.digest},i64(a.size),path)}
        }
    }
    sync.mutex_lock(&sv.commit_lock)
    defer sync.mutex_unlock(&sv.commit_lock)
    release_held(sv,m) or_return
    why=release_account_room(sv,account,m) or_return
    if why!="" {return why,.Too_Large}
    digests:[len(m.artifacts)]online.Release_Digest
    for &a,i in m.artifacts[:m.artifact_count] {digests[i]=a.digest}
    now:=time.now()._nsec
    release_publish(b,se.key,m,digests[:m.artifact_count],now) or_return
    // It is published. What is not let go now, the sweep lets go.
    if channels,ce:=release_channels(b,account);ce==.None {_=release_trim(sv,channels,now)}
    // Cache by release so a rollback never shows the artwork of a later build.
    for ext,k in ([2]string{"png","txt"}) {
        path:=release_cover_path(sv,m.game_id,m.release_id,ext)
        if len(files[k])>0 && (os.is_dir(os.dir(path)) || os.make_directory_all(os.dir(path))==nil) {
            _=base.file_write_atomic(path,files[k])
        }
    }
    return
}

@(private)
release_cover_path :: proc(sv:^Service,game:online.Game_Id,release:online.Release_Id,ext:="png") -> string {
    return fmt.tprintf("%s/catalog/%s/%s.%s",sv.root,hub.id_text(game),hub.id_text(release),ext)
}

@(private)
release_full_why :: proc(se:^Release_Caller) -> string {
    switch {
    case se.disk_full: return hub.disk_why(se.service)
    case se.over: return fmt.tprintf("an account publishes up to %s in all its games and these packages take more",
                                     base.bytes_text(se.service.config.release_account_quota))
    }
    return "the server has no room for more releases: ask who runs it"
}

@(private)
request_release :: proc(se:^Release_Caller,kind:online.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.service
    b:=sv.backing
    account:kai.Principal_Id
    // The other requests go on with what one of these granted.
    if kind==.Release_Upload_Begin || kind==.Release_Commit || kind==.Release_Room {
        account=authority.user_of(b,se.key)
        if account=={} {
            return hub.refuse(se,id,.Unauthorized,"a game is published by an account: sign this device in to one first")
        }
    }
    if kind<=.Release_Upload_Finish {
        se.disk_full,se.over=false,false
        named:Named
        // What it lets go must still be no release's when it goes.
        begins:=kind==.Release_Upload_Begin
        if begins {sync.mutex_lock(&sv.commit_lock)}
        defer if begins {sync.mutex_unlock(&sv.commit_lock)}
        if begins {
            channels,ce:=release_channels(b,account)
            if ce!=.None {return hub.settle(se,id,ce)}
            named=release_named(channels)
        }
        body:[]u8
        why:kai.Refusal
        copied:[1]bool
        if kind==.Release_Upload_Copy {
            copied[0],why=release_copy(se,r)
            body=mem.slice_to_bytes(copied[:])
        } else {body,why=release_upload(se,kind,r,account,named)}
        if why==.Full {return hub.refuse(se,id,why,release_full_why(se))}
        if why!=.None {
            return hub.refuse(se,id,why,"release upload failed: check size, offset and digest")
        }
        return hub.answer(se,id,body)
    }
    if kind==.Release_Commit {
        m,e:=online.release_manifest_decode(r.data)
        if e!=.None {return hub.refuse(se,id,.Invalid,"invalid signed release manifest")}
        if m.signing_key!=se.key {return hub.settle(se,id,.Unauthorized)}
        why,ce:=release_commit(se,account,&m)
        if why!="" {return hub.refuse(se,id,.Full,why)}
        return hub.settle(se,id,ce)
    }
    game:=kai.read_value(r,online.Game_Id)
    if kind==.Release_Room {
        size:=i64(kai.read_value(r,i64le))
        if !hub.whole(r) || size<=0 {return hub.settle(se,id,.Invalid_Argument)}
        why,ae:=release_account_fits(sv,account,game,size)
        if why!="" {return hub.refuse(se,id,ae==.Too_Large?.Full:.Unauthorized,why)}
        if ae!=.None {return hub.settle(se,id,ae)}
        se.disk_full,se.over=false,false
        sync.mutex_lock(&sv.release_lock)
        room:=release_room(se,size)
        sync.mutex_unlock(&sv.release_lock)
        if room==.Full {return hub.refuse(se,id,room,release_full_why(se))}
        return hub.settle(se,id,room==.None?.None:.Io)
    }
    if kind==.Release_List {
        if !hub.whole(r) {return false}
        d,e:=release_read(b,game)
        if e!=.None {return hub.settle(se,id,e)}
        trusted:=release_trusted(b,&d,se.key)
        ids:[online.RELEASES_MAX]online.Release_Id
        n:=0
        for &x in d.releases {
            if x.version==online.RELEASE_VERSION && (trusted || release_shown(&d,&x)) {ids[n]=x.release_id;n+=1}
        }
        if n==0 {return hub.settle(se,id,.Unauthorized)}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,d.head)
        kai.write_value(&w,u16le(n))
        for item in ids[:n] {kai.write_value(&w,item)}
        if w.failed {return hub.settle(se,id,.Out_Of_Memory)}
        return hub.answer(se,id,w.data[:])
    }
    if kind==.Release_Remove {return request_remove(se,id,game,r)}
    version:=kai.read_value(r,online.Release_Id)
    if r.short || kind!=.Release_Download_Chunk && kind!=.Release_Locate && !hub.whole(r) {return false}
    x,e:=release_get(b,game,se.key,version,&se.release_access,kind==.Release_Rollback)
    if e!=.None {return hub.settle(se,id,e)}
    if kind==.Release_Rollback {
        if version=={} {return hub.settle(se,id,.Invalid_Argument)}
        if he:=release_held(sv,&x.manifest);he!=.None {return hub.settle(se,id,he)}
        sync.mutex_lock(&sv.commit_lock)
        defer sync.mutex_unlock(&sv.commit_lock)
        why,ae:=release_account_room(sv,x.publisher,&x.manifest)
        if why!="" {return hub.refuse(se,id,.Full,why)}
        if ae!=.None {return hub.settle(se,id,ae)}
        return hub.settle(se,id,release_rollback(b,game,se.key,version))
    }
    if kind==.Release_Resolve {return hub.answer(se,id,mem.ptr_to_bytes(&x.manifest))}
    if x.version!=online.RELEASE_VERSION {return hub.settle(se,id,.Missing)}
    target:=kai.read_value(r,online.Release_Target)
    package_:^online.Release_Artifact
    for &a in x.artifacts[:x.artifact_count] {if a.target==target {package_=&a}}
    if package_==nil || version=={} {return hub.settle(se,id,.Missing)}
    key:=Object_Key{x.publisher,package_.digest}
    if kind==.Release_Locate {
        count:=int(kai.read_value(r,u16le))
        if count==0 || count>online.RELEASE_SPANS {return hub.settle(se,id,.Invalid_Argument)}
        spans:=make([][2]i64,count,context.temp_allocator)
        for &span in spans {
            y:=kai.read_value(r,online.Release_Span)
            if u64(y.offset)>u64(max(i64)) || u64(y.size)>u64(max(i64)) {return hub.settle(se,id,.Invalid_Argument)}
            span={i64(y.offset),i64(y.size)}
        }
        if !hub.whole(r) {return false}
        body,le:=hub.blob_locate(&sv.blobs,object_name(key),spans)
        if le!=.None {return hub.settle(se,id,le==.Invalid_Argument?.Invalid_Argument:.Io)}
        return hub.answer(se,id,body)
    }
    offset:=i64(kai.read_value(r,i64le))
    size:=i64(kai.read_value(r,u32le))
    if !hub.whole(r) || offset<0 || size<=0 || size>kai.FRAME_FILL || offset>=i64(package_.size) {
        return hub.settle(se,id,.Invalid_Argument)
    }
    bytes,me:=make([]u8,int(min(i64(package_.size)-offset,size)),context.temp_allocator)
    if me!=nil {return hub.settle(se,id,.Out_Of_Memory)}
    if object_get(sv,key,offset,bytes)!=.None {return hub.settle(se,id,.Io)}
    return hub.answer(se,id,bytes)
}

@(private)
request_remove :: proc(se:^Release_Caller,id:u32,game:online.Game_Id,r:^kai.Reader) -> bool {
    sv:=se.service
    secret:=kai.read_value(r,[32]u8)
    allow:=kai.read_value(r,u8)
    if !hub.whole(r) || allow>1 {return false}
    by:kai.Principal_Id
    if secret=={} {
        by=authority.user_of(sv.backing,se.key)
        if by=={} || allow==1 {return hub.settle(se,id,.Unauthorized)}
    } else if !hub.is_operator(sv,secret) {return hub.settle(se,id,.Unauthorized)}
    sync.mutex_lock(&sv.commit_lock)
    defer sync.mutex_unlock(&sv.commit_lock)
    d,e:=release_read(sv.backing,game)
    before:=e==.None?release_named({d}):Named{}
    if re:=release_remove(sv.backing,game,by,allow==1);re!=.None {return hub.settle(se,id,re)}
    if channels,ce:=release_channels(sv.backing,d.publisher);ce==.None && len(before)>0 {release_forget(sv,before,channels)}
    os.remove_all(fmt.tprintf("%s/catalog/%s",sv.root,hub.id_text(game)))
    return hub.answer(se,id)
}
