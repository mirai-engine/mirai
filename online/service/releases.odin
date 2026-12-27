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
Release_Upload :: struct {
    key:Object_Key,
    size:i64,
    duplicate:bool,
    proof:blake3.Hasher,
}

@(private)
release_supplied :: proc(se:^Release_Caller,digest:store.Hash) {
    if slice.contains(se.supplied[:],digest) {return}
    copy(se.supplied[1:],se.supplied[:2])
    se.supplied[0]=digest
}

@(private)
Stage_Usage :: struct {bytes:i64,files:int}

@(private)
STAGE_BYTES :: 4<<30

@(private)
stage_room :: proc(sv:^Service,key:kai.Key,extra:i64,create:bool) -> kai.Refusal {
    usage:=sv.staged[key]
    limit:=max(i64(STAGE_BYTES),sv.config.release_max_bytes)
    if extra>limit-usage.bytes || create && usage.files>=256 {return .Full}
    return .None
}

@(private)
release_room :: proc(se:^Release_Caller,additional:i64) -> kai.Refusal {
    sv:=se.service
    if sv.release_used<0 {
        used,e:=hub.blobs_bytes(&sv.blobs,objects_folder(sv))
        clear(&sv.staged)
        partial,pe:=staging_scan(sv)
        if e!=.None || pe!=.None || used<0 || used>max(i64)-partial {return .Failed}
        sv.release_used=used+partial
    }
    if additional>sv.config.release_quota-sv.release_used {return .Full}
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
release_upload :: proc(se:^Release_Caller,kind:online.Msg,r:^kai.Reader) -> (
    body:[]u8,refusal:kai.Refusal,
) {
    sv:=se.service
    sync.mutex_lock(&sv.release_lock)
    defer sync.mutex_unlock(&sv.release_lock)
    if kind==.Release_Upload_Begin {
        se.release={}
        key:=Object_Key{se.key,kai.read_value(r,store.Hash)}
        size:=i64(kai.read_value(r,i64le))
        if !hub.whole(r) || key.digest=={} || size<=0 {return nil,.Invalid}
        if size>sv.config.release_max_bytes {return nil,.Full}
        offset,e:=object_head(sv,key)
        sealed:=e==.None
        if sealed {
            if offset!=size {return nil,.Invalid}
            // An old seal under this device may belong to a different game.
            if !slice.contains(se.supplied[:],key.digest) {
                sealed,offset=false,0
                se.release={key=key,size=size,duplicate=true}
            }
        } else {
            if e!=.Missing {return nil,.Failed}
            offset,e=hub.object_stat(object_path(sv,key,true))
            if e!=.None && e!=.Missing {return nil,.Failed}
            if offset>size {return nil,.Invalid}
            release_room(se,size-offset) or_return
            stage_room(sv,se.key,size-offset,e==.Missing) or_return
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
    path:=object_path(sv,u.key,true)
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
    if u.duplicate {
        if u.proof.length!=u64(u.size) || store.Hash(blake3.final(&u.proof))!=u.key.digest {
            return nil,.Invalid
        }
        release_supplied(se,u.key.digest)
        se.release={}
        return nil,.None
    }
    if at,e:=hub.object_stat(path);e!=.None || at!=u.size {return nil,.Stale}
    defer se.release={}
    release_room(se,0) or_return
    sv.sealing[u.key]=true
    sync.mutex_unlock(&sv.release_lock)
    verified:=object_verify(sv,u.key,u.size,path)
    if verified==.None {
        f,e:=os.open(path,{.Write})
        if e!=nil {verified=.Io}
        else {
            if os.sync(f)!=nil {verified=.Io}
            os.close(f)
        }
    }
    sync.mutex_lock(&sv.release_lock)
    delete_key(&sv.sealing,u.key)
    if e:=verified;e!=.None {
        if e!=.Corrupt || os.remove(path)!=nil {return nil,.Failed}
        sv.release_used=-1
        return nil,.Invalid
    }
    if sv.blobs.put(sv.blobs.data,object_name(sv,u.key),path)!=.None {
        sv.release_used=-1
        return nil,.Failed
    }
    release_supplied(se,u.key.digest)
    usage:=sv.staged[se.key]
    usage.bytes-=u.size
    usage.files-=1
    if usage.files==0 {delete_key(&sv.staged,se.key)}
    else {sv.staged[se.key]=usage}
    return nil,.None
}

// Adds bytes at offset, where the current upload has come to. The release lock is held.
@(private)
release_append :: proc(se:^Release_Caller,offset:i64,bytes:[]u8) -> kai.Refusal {
    sv,u,n:=se.service,&se.release,i64(len(bytes))
    if u.duplicate {
        if u.proof.length!=u64(offset) {return .Stale}
        return blake3.update(&u.proof,bytes)?.None:.Failed
    }
    if _,e:=object_head(sv,u.key);e!=.Missing {return .Stale}
    release_room(se,n) or_return
    path:=object_path(sv,u.key,true)
    actual,stat:=hub.object_stat(path)
    if stat!=.Missing && stat!=.None {return .Failed}
    if offset!=actual {return .Stale}
    stage_room(sv,se.key,n,stat==.Missing) or_return
    dir:=object_dir(sv,true)
    if !os.is_dir(dir) && os.make_directory_all(dir)!=nil {return .Failed}
    f,e:=os.open(path,{.Write,.Create},{.Read_User,.Write_User})
    if e!=nil {return .Failed}
    defer os.close(f)
    written,we:=os.write_at(f,bytes,offset)
    if we!=nil || written!=len(bytes) {sv.release_used=-1;return .Failed}
    sv.release_used+=n
    usage:=sv.staged[se.key]
    usage.bytes+=n
    if stat==.Missing {usage.files+=1}
    sv.staged[se.key]=usage
    return .None
}

// Continues the current upload with a range of a release its publisher may
// replace. Bytes that cannot be read or are others than the publisher says are
// not copied: the publisher sends its own.
@(private)
release_copy :: proc(se:^Release_Caller,r:^kai.Reader) -> (copied:bool,refusal:kai.Refusal) {
    sv,u:=se.service,&se.release
    game:=kai.read_value(r,online.Game_Id)
    version:=kai.read_value(r,online.Release_Id)
    target:=kai.read_value(r,online.Release_Target)
    from:=i64(kai.read_value(r,i64le))
    offset:=i64(kai.read_value(r,i64le))
    size:=i64(kai.read_value(r,u32le))
    digest:=kai.read_value(r,store.Hash)
    if !hub.whole(r) || u.size<=0 || version=={} || size<=0 || size>online.RELEASE_COPY || from<0 ||
       offset<0 || offset>u.size-size {return false,.Invalid}
    x,e:=release_get(sv.backing,game,se.key,version,write=true)
    if e!=.None {return false,hub.refusal_of(e)}
    if x.version!=online.RELEASE_VERSION {return false,.None}
    owners,oe:=release_objects(sv.backing,&x)
    if oe!=.None {return false,hub.refusal_of(oe)}
    for &a,i in x.artifacts[:x.artifact_count] {
        if a.target!=target {continue}
        if from>i64(a.size)-size {return false,.Invalid}
        bytes,me:=make([]u8,int(size))
        if me!=nil {return false,.Failed}
        defer delete(bytes)
        if object_get(sv,{owners[i],a.digest},from,bytes)!=.None ||
           store.address_of_bytes(bytes)!=digest {return false,.None}
        sync.mutex_lock(&sv.release_lock)
        defer sync.mutex_unlock(&sv.release_lock)
        if sv.sealing[u.key] {return false,.Busy}
        release_append(se,offset,bytes) or_return
        return true,.None
    }
    return false,.Missing
}

@(private)
release_check_objects :: proc(sv:^Service,m:^online.Release_Manifest,keys:Release_Objects,catalog:^Catalog_Assets=nil) ->
    (verified:[3]store.Hash,error:authority.Error) {
    for &a,i in m.artifacts[:m.artifact_count] {
        if keys[i]=={} {return {},.Missing}
        if e:=object_verify(sv,{keys[i],a.digest},i64(a.size),catalog=catalog);e!=.None {
            return {},e==.Missing?.Missing:.Corrupt
        }
        verified[i]=a.digest
    }
    return
}

@(private)
release_commit :: proc(se:^Release_Caller,m:^online.Release_Manifest) -> authority.Error {
    b:=se.service.backing
    head,e:=release_get(b,m.game_id,se.key,write=true)
    if e!=.None && e!=.Missing {return e}
    if e==.None {
        // An exact retry must not move the head, even following a rollback.
        old,oe:=release_get(b,m.game_id,se.key,m.release_id,write=true)
        if oe==.None {
            if old.manifest!=m^ {return .Exists}
            owners:=release_objects(b,&old) or_return
            _=release_check_objects(se.service,m,owners) or_return
            return .None
        }
        if oe!=.Missing {return oe}
    }
    owners,prior:Release_Objects
    source:online.Release_Id
    for &a,i in m.artifacts[:m.artifact_count] {
        if slice.contains(se.supplied[:],a.digest) {
            owners[i]=se.key
            continue
        }
        if head.version!=online.RELEASE_VERSION {return .Missing}
        for &old,j in head.artifacts[:head.artifact_count] {
            if old!=a {continue}
            if source=={} {
                prior=release_objects(b,&head) or_return
                source=head.release_id
            }
            owners[i]=prior[j]
            break
        }
    }
    catalog:Catalog_Assets
    verified:=release_check_objects(se.service,m,owners,&catalog) or_return
    release_publish(b,se.key,m,verified[:m.artifact_count],time.now()._nsec,
                              owners,source) or_return
    if len(catalog.cover)>0 || len(catalog.about)>0 {
        // Cache by release so a rollback never shows the artwork of a later build.
        path:=release_cover_path(se.service,m.game_id,m.release_id)
        if os.make_directory_all(os.dir(path))==nil {
            if len(catalog.cover)>0 {_=base.file_write_atomic(path,catalog.cover)}
            if len(catalog.about)>0 {
                _=base.file_write_atomic(release_cover_path(se.service,m.game_id,m.release_id,"txt"),catalog.about)
            }
        }
    }
    return .None
}

@(private)
release_cover_path :: proc(sv:^Service,game:online.Game_Id,release:online.Release_Id,ext:="png") -> string {
    return fmt.tprintf("%s/catalog/%s/%s.%s",sv.root,hub.id_text(game),hub.id_text(release),ext)
}

@(private)
request_release :: proc(se:^Release_Caller,kind:online.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.service
    allow:=sv.config.release_allow[:]
    if kind<=.Release_Commit || kind==.Release_Rollback {
        if !(len(allow)==0 && sv.config.release_open || slice.contains(allow,se.key)) {
            return hub.refuse(se,id,.Unauthorized,"this device is not a pilot publisher")
        }
        // The other requests go on with what one of these granted.
        if (kind==.Release_Upload_Begin || kind==.Release_Commit) && authority.user_of(sv.backing,se.key)=={} {
            return hub.refuse(se,id,.Unauthorized,"a game is published by an account: sign this device in to one first")
        }
    }
    if kind<=.Release_Upload_Finish {
        se.disk_full=false
        body:[]u8
        why:kai.Refusal
        copied:[1]bool
        if kind==.Release_Upload_Copy {
            copied[0],why=release_copy(se,r)
            body=mem.slice_to_bytes(copied[:])
        } else {body,why=release_upload(se,kind,r)}
        if why==.Full {
            return hub.refuse(se,id,why,se.disk_full?hub.disk_why(sv):"release upload or storage limit exceeded")
        }
        if why!=.None {
            return hub.refuse(se,id,why,"release upload failed: check size, offset and digest")
        }
        return hub.answer(se,id,body)
    }
    b:=sv.backing
    if kind==.Release_Commit {
        m,e:=online.release_manifest_decode(r.data)
        if e!=.None {return hub.refuse(se,id,.Invalid,"invalid signed release manifest")}
        if m.signing_key!=se.key {return hub.settle(se,id,.Unauthorized)}
        for &a in m.artifacts[:m.artifact_count] {
            if i64(a.size)>sv.config.release_max_bytes {
                return hub.refuse(se,id,.Full,"release artifact exceeds the upload limit")
            }
        }
        defer se.supplied={}
        return hub.settle(se,id,release_commit(se,&m))
    }
    game:=kai.read_value(r,online.Game_Id)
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
    version:=kai.read_value(r,online.Release_Id)
    if r.short || kind!=.Release_Download_Chunk && !hub.whole(r) {return false}
    x,e:=release_get(b,game,se.key,version,&se.release_access,kind==.Release_Rollback)
    if e!=.None {return hub.settle(se,id,e)}
    if kind==.Release_Rollback {
        if version=={} {return hub.settle(se,id,.Invalid_Argument)}
        owners,oe:=release_objects(b,&x)
        if oe!=.None {return hub.settle(se,id,oe)}
        if _,ve:=release_check_objects(sv,&x.manifest,owners);ve!=.None {return hub.settle(se,id,ve)}
        return hub.settle(se,id,release_rollback(b,game,se.key,version))
    }
    if kind==.Release_Resolve {return hub.answer(se,id,mem.ptr_to_bytes(&x.manifest))}
    if x.version!=online.RELEASE_VERSION {return hub.settle(se,id,.Missing)}
    target:=kai.read_value(r,online.Release_Target)
    offset:=i64(kai.read_value(r,i64le))
    size:=i64(kai.read_value(r,u32le))
    if !hub.whole(r) || version=={} || offset<0 || size<=0 || size>kai.FRAME_FILL {
        return hub.settle(se,id,.Invalid_Argument)
    }
    owners:=&se.release_access.objects
    if owners^=={} {
        keys,oe:=release_objects(b,&x)
        if oe!=.None {return hub.settle(se,id,oe)}
        owners^=keys
    }
    for &a,i in x.artifacts[:x.artifact_count] {
        if a.target!=target {continue}
        if offset>=i64(a.size) {return hub.settle(se,id,.Invalid_Argument)}
        bytes,me:=make([]u8,int(min(i64(a.size)-offset,size)),context.temp_allocator)
        if me!=nil {return hub.settle(se,id,.Out_Of_Memory)}
        key:=Object_Key{owners[i],a.digest}
        if object_get(sv,key,offset,bytes)!=.None {return hub.settle(se,id,.Io)}
        return hub.answer(se,id,bytes)
    }
    return hub.settle(se,id,.Missing)
}
