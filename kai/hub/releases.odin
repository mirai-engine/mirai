package hub

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:std/blake3"
import "mirai:std/serial"
import "mirai:store"

@(private)
Release_Upload :: struct {
    key:Object_Key,
    size:i64,
    duplicate:bool,
    proof:blake3.Hasher,
}

@(private)
release_supplied :: proc(se:^Caller,digest:store.Hash) {
    if slice.contains(se.supplied[:],digest) {return}
    copy(se.supplied[1:],se.supplied[:2])
    se.supplied[0]=digest
}

@(private)
Stage_Usage :: struct {bytes:i64,files:int}

@(private)
STAGE_BYTES :: 4<<30

@(private)
stage_room :: proc(sv:^Server,key:kai.Key,extra:i64,create:bool) -> kai.Refusal {
    usage:=sv.staged[key]
    limit:=max(i64(STAGE_BYTES),sv.options.release_max_bytes)
    if extra>limit-usage.bytes || create && usage.files>=256 {return .Full}
    return .None
}

@(private)
release_room :: proc(sv:^Server,additional:i64) -> kai.Refusal {
    if sv.release_used<0 {
        used,e:=sv.objects.size(sv.objects.data)
        clear(&sv.staged)
        partial,pe:=staging_scan(sv)
        if e!=.None || pe!=.None || used<0 || used>max(i64)-partial {return .Failed}
        sv.release_used=used+partial
    }
    if additional>sv.options.release_quota-sv.release_used {return .Full}
    return .None
}

// Only the staging files are mutable. Serialize their offsets and quota
// accounting across connections, then release the lock before sending a reply.
@(private)
release_upload :: proc(se:^Caller,kind:kai.Msg,r:^kai.Reader) -> (
    body:[]u8,refusal:kai.Refusal,
) {
    sv:=se.sv
    sync.mutex_lock(&sv.release_lock)
    defer sync.mutex_unlock(&sv.release_lock)
    if kind==.Release_Upload_Begin {
        se.release={}
        key:=Object_Key{se.key,kai.read_value(r,store.Hash)}
        size:=i64(kai.read_value(r,i64le))
        if !whole(r) || key.digest=={} || size<=0 {return nil,.Invalid}
        if size>sv.options.release_max_bytes {return nil,.Full}
        offset,e:=sv.objects.head(sv.objects.data,key)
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
            offset,e=object_stat(object_path(sv,key,true))
            if e!=.None && e!=.Missing {return nil,.Failed}
            if offset>size {return nil,.Invalid}
            release_room(sv,size-offset) or_return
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
        if r.short || n<=0 || n>kai.RELEASE_CHUNK || offset<0 || offset>u.size-n {
            return nil,.Invalid
        }
        if u.duplicate {
            if u.proof.length!=u64(offset) {return nil,.Stale}
            if !blake3.update(&u.proof,bytes) {return nil,.Failed}
            return nil,.None
        }
        if _,e:=sv.objects.head(sv.objects.data,u.key);e!=.Missing {return nil,.Stale}
        release_room(sv,n) or_return
        actual,stat:=object_stat(path)
        if stat!=.Missing && stat!=.None {return nil,.Failed}
        if offset!=actual {return nil,.Stale}
        stage_room(sv,se.key,n,stat==.Missing) or_return
        dir:=object_dir(sv,true)
        if !os.is_dir(dir) && os.make_directory_all(dir)!=nil {return nil,.Failed}
        f,e:=os.open(path,{.Write,.Create},{.Read_User,.Write_User})
        if e!=nil {return nil,.Failed}
        defer os.close(f)

        written,we:=os.write_at(f,bytes,offset)
        if we!=nil || written!=len(bytes) {sv.release_used=-1;return nil,.Failed}
        sv.release_used+=n
        usage:=sv.staged[se.key]
        usage.bytes+=n
        if stat==.Missing {usage.files+=1}
        sv.staged[se.key]=usage
        return nil,.None
    }
    if !whole(r) {return nil,.Invalid}
    if u.duplicate {
        if u.proof.length!=u64(u.size) || store.Hash(blake3.final(&u.proof))!=u.key.digest {
            return nil,.Invalid
        }
        release_supplied(se,u.key.digest)
        se.release={}
        return nil,.None
    }
    if at,e:=object_stat(path);e!=.None || at!=u.size {return nil,.Stale}
    defer se.release={}
    release_room(sv,0) or_return
    sv.sealing[u.key]=true
    sync.mutex_unlock(&sv.release_lock)
    verified:=object_verify(&sv.objects,u.key,u.size,path)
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
    if sv.objects.put(sv.objects.data,u.key,path)!=.None {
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

@(private)
release_check_objects :: proc(sv:^Server,m:^kai.Release_Manifest,keys:authority.Release_Objects,catalog:^Catalog_Assets=nil) ->
    (verified:[3]store.Hash,error:authority.Error) {
    for &a,i in m.artifacts[:m.artifact_count] {
        if keys[i]=={} {return {},.Missing}
        if e:=object_verify(&sv.objects,{keys[i],a.digest},i64(a.size),catalog=catalog);e!=.None {
            return {},e==.Missing?.Missing:.Corrupt
        }
        verified[i]=a.digest
    }
    return
}

@(private)
release_commit :: proc(se:^Caller,m:^kai.Release_Manifest) -> authority.Error {
    b:=se.sv.backing
    head,e:=authority.release_get(b,m.game_id,se.key,write=true)
    if e!=.None && e!=.Missing {return e}
    if e==.None {
        // An exact retry must not move the head, even following a rollback.
        old,oe:=authority.release_get(b,m.game_id,se.key,m.release_id,write=true)
        if oe==.None {
            if old.manifest!=m^ {return .Exists}
            owners:=authority.release_objects(b,&old) or_return
            _=release_check_objects(se.sv,m,owners) or_return
            return .None
        }
        if oe!=.Missing {return oe}
    }
    owners,prior:authority.Release_Objects
    source:kai.Release_Id
    for &a,i in m.artifacts[:m.artifact_count] {
        if slice.contains(se.supplied[:],a.digest) {
            owners[i]=se.key
            continue
        }
        if head.version!=kai.RELEASE_VERSION {return .Missing}
        for &old,j in head.artifacts[:head.artifact_count] {
            if old!=a {continue}
            if source=={} {
                prior=authority.release_objects(b,&head) or_return
                source=head.release_id
            }
            owners[i]=prior[j]
            break
        }
    }
    catalog:Catalog_Assets
    verified:=release_check_objects(se.sv,m,owners,&catalog) or_return
    authority.release_publish(b,se.key,m,verified[:m.artifact_count],time.now()._nsec,
                              owners,source) or_return
    if len(catalog.cover)>0 || len(catalog.about)>0 {
        // Cache by release so a rollback never shows the artwork of a later build.
        path:=release_cover_path(se.sv,m.game_id,m.release_id)
        if os.make_directory_all(os.dir(path))==nil || os.is_dir(os.dir(path)) {
            if len(catalog.cover)>0 {_=serial.file_write_atomic(path,catalog.cover)}
            if len(catalog.about)>0 {
                _=serial.file_write_atomic(release_cover_path(se.sv,m.game_id,m.release_id,"txt"),catalog.about)
            }
        }
    }
    return .None
}

@(private)
release_cover_path :: proc(sv:^Server,game:kai.Game_Id,release:kai.Release_Id,ext:="png") -> string {
    return fmt.tprintf("%s/catalog/%s/%s.%s",sv.root,id_text(game),id_text(release),ext)
}

@(private)
request_release :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.sv
    allow:=sv.options.release_allow
    if kind<=.Release_Commit || kind==.Release_Rollback {
        if !(len(allow)==0 && sv.options.release_open || slice.contains(allow,se.key)) {
            return refuse(se,id,.Unauthorized,"this device is not a pilot publisher")
        }
    }
    if kind<=.Release_Upload_Finish {
        body,why:=release_upload(se,kind,r)
        if why==.Full {return refuse(se,id,why,"release upload or storage limit exceeded")}
        if why!=.None {
            return refuse(se,id,why,"release upload failed: check size, offset and digest")
        }
        return answer(se,id,body)
    }
    b:=sv.backing
    if kind==.Release_Commit {
        m,e:=kai.release_manifest_decode(r.data)
        if e!=.None {return refuse(se,id,.Invalid,"invalid signed release manifest")}
        if m.signing_key!=se.key {return settle(se,id,.Unauthorized)}
        for &a in m.artifacts[:m.artifact_count] {
            if i64(a.size)>sv.options.release_max_bytes {
                return refuse(se,id,.Full,"release artifact exceeds the upload limit")
            }
        }
        defer se.supplied={}
        return settle(se,id,release_commit(se,&m))
    }
    game:=kai.read_value(r,kai.Game_Id)
    if kind==.Release_List {
        if !whole(r) {return false}
        d,e:=authority.release_read(b,game)
        if e!=.None {return settle(se,id,e)}
        ids:[authority.RELEASES_MAX]kai.Release_Id
        n:=0
        for &x in d.releases {
            if x.version==kai.RELEASE_VERSION && authority.release_visible(&d,&x,se.key) {ids[n]=x.release_id;n+=1}
        }
        if n==0 {return settle(se,id,.Unauthorized)}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,d.head)
        kai.write_value(&w,u16le(n))
        for item in ids[:n] {kai.write_value(&w,item)}
        if w.failed {return settle(se,id,.Out_Of_Memory)}
        return answer(se,id,w.data[:])
    }
    version:=kai.read_value(r,kai.Release_Id)
    if r.short || kind!=.Release_Download_Chunk && !whole(r) {return false}
    x,e:=authority.release_get(b,game,se.key,version,&se.release_access,kind==.Release_Rollback)
    if e!=.None {return settle(se,id,e)}
    if kind==.Release_Rollback {
        if version=={} {return settle(se,id,.Invalid_Argument)}
        owners,oe:=authority.release_objects(b,&x)
        if oe!=.None {return settle(se,id,oe)}
        if _,ve:=release_check_objects(sv,&x.manifest,owners);ve!=.None {return settle(se,id,ve)}
        return settle(se,id,authority.release_rollback(b,game,se.key,version))
    }
    if kind==.Release_Resolve {return answer(se,id,mem.ptr_to_bytes(&x.manifest))}
    if x.version!=kai.RELEASE_VERSION {return settle(se,id,.Missing)}
    target:=kai.read_value(r,kai.Release_Target)
    offset:=i64(kai.read_value(r,i64le))
    size:=i64(kai.read_value(r,u32le))
    if !whole(r) || version=={} || offset<0 || size<=0 || size>kai.FRAME_FILL {
        return settle(se,id,.Invalid_Argument)
    }
    owners:=&se.release_access.objects
    if owners^=={} {
        keys,oe:=authority.release_objects(b,&x)
        if oe!=.None {return settle(se,id,oe)}
        owners^=keys
    }
    for &a,i in x.artifacts[:x.artifact_count] {
        if a.target!=target {continue}
        if offset>=i64(a.size) {return settle(se,id,.Invalid_Argument)}
        bytes,me:=make([]u8,int(min(i64(a.size)-offset,size)),context.temp_allocator)
        if me!=nil {return settle(se,id,.Out_Of_Memory)}
        key:=Object_Key{owners[i],a.digest}
        if sv.objects.get(sv.objects.data,key,offset,bytes)!=.None {return settle(se,id,.Io)}
        return answer(se,id,bytes)
    }
    return settle(se,id,.Missing)
}
