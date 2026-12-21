package remote

import "base:runtime"
import "core:crypto"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "mirai:std/blake3"
import "core:slice"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// Resume partial uploads after reconnecting. Completed uploads authorize the next
// commit on this connection. Other commits can reuse exact artifacts from the game head.
release_upload_begin :: proc(l:^Session,digest:store.Hash,size:i64) -> (
    offset:i64,sealed:bool,error:kai.Error,
) {
    if digest=={} || size<=0 || size>kai.RELEASE_BYTES_MAX {return 0,false,.Invalid_Argument}
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,digest)
    kai.write_value(&w,i64le(size))
    reply:=send(l,.Release_Upload_Begin,&w) or_return
    r:=kai.Reader{data=reply}
    at:=i64(kai.read_value(&r,i64le))
    done:=kai.read_value(&r,u8)
    if r.short || r.at!=len(reply) || at<0 || at>size || done>1 || done==1 && at!=size {
        return 0,false,session_fail(l,.Corrupt)
    }
    return at,done==1,.None
}

@(private)
release_write :: proc(l:^Session,kind:kai.Msg,body:[]u8=nil,more:[]u8=nil) -> kai.Error {
    id:=ask(l,kind,body,more) or_return
    reply:=answer_wait(l,id) or_return
    if len(reply)!=0 {return session_fail(l,.Corrupt)}
    return .None
}

release_upload_chunk :: proc(l:^Session,offset:i64,bytes:[]u8) -> kai.Error {
    if offset<0 || len(bytes)==0 || len(bytes)>kai.RELEASE_CHUNK {return .Invalid_Argument}
    at:=i64le(offset)
    return release_write(l,.Release_Upload_Chunk,mem.ptr_to_bytes(&at),bytes)
}

release_upload_finish :: proc(l:^Session) -> kai.Error {
    return release_write(l,.Release_Upload_Finish)
}

// Commit independently when a build streamed its packages through the upload calls.
release_commit :: proc(l:^Session,m:^kai.Release_Manifest) -> kai.Error {
    manifest:=kai.release_manifest_encode(m) or_return
    if m.signing_key!=l.identity.key {return .Unauthorized}
    return release_write(l,.Release_Commit,manifest)
}

// Empty slots reuse exact head artifacts or retry an already committed manifest.
release_publish :: proc(l:^Session,m:^kai.Release_Manifest,packages:[][]u8) -> kai.Error {
    manifest:=kai.release_manifest_encode(m) or_return
    if m.signing_key!=l.identity.key {return .Unauthorized}
    if len(packages)!=int(m.artifact_count) {return .Invalid_Argument}
    for bytes,i in packages {
        a:=&m.artifacts[i]
        if len(bytes)==0 {continue}
        if i64(len(bytes))!=i64(a.size) || store.address_of_bytes(bytes)!=a.digest {return .Corrupt}
        offset,sealed:=release_upload_begin(l,a.digest,i64(a.size)) or_return
        if sealed {continue}
        for offset<i64(a.size) {
            end:=min(offset+kai.RELEASE_CHUNK,i64(a.size))
            release_upload_chunk(l,offset,bytes[offset:end]) or_return
            offset=end
        }
        release_upload_finish(l) or_return
    }
    return release_write(l,.Release_Commit,manifest)
}

@(private)
Release_Query :: struct #packed {
    game:kai.Game_Id,
    id:kai.Release_Id,
}

release_get :: proc(l:^Session,game:kai.Game_Id,id:kai.Release_Id={}) -> (
    manifest:kai.Release_Manifest,error:kai.Error,
) {
    if game=={} {return {},.Invalid_Argument}
    q:=Release_Query{game,id}
    bytes:=call(l,.Release_Resolve,mem.ptr_to_bytes(&q)) or_return
    m,e:=kai.release_manifest_decode(bytes)
    if e==.Version {return {},e}
    if e!=.None {return {},session_fail(l,e)}
    if m.game_id!=game || id!={} && id!=m.release_id {return {},session_fail(l,.Corrupt)}
    return m,.None
}

@(private)
download_artifact :: proc(m:^kai.Release_Manifest,target:kai.Release_Target,max_bytes:i64) -> (
    artifact:^kai.Release_Artifact,error:kai.Error,
) {
    kai.release_manifest_verify(m) or_return
    for &a in m.artifacts[:m.artifact_count] {
        if a.target!=target {continue}
        if i64(a.size)>max_bytes {return nil,.Too_Large}
        return &a,.None
    }
    return nil,.Missing
}

// Bytes [offset, offset+len(out)) of a target's artifact, in requests of at most FRAME_FILL.
// The caller checks them: against the artifact's digest or the addresses of its tree.
release_read :: proc(l:^Session,m:^kai.Release_Manifest,a:^kai.Release_Artifact,offset:i64,
                     out:[]u8) -> kai.Error {
    if offset<0 || i64(len(out))>i64(a.size) || offset>i64(a.size)-i64(len(out)) {return .Invalid_Argument}
    q:struct #packed {game:kai.Game_Id,id:kai.Release_Id,target:kai.Release_Target,offset:i64le,size:u32le}
    q.game,q.id,q.target=m.game_id,m.release_id,a.target
    for at:=0;at<len(out); {
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return .Unreachable}
        n:=min(len(out)-at,kai.FRAME_FILL)
        q.offset,q.size=i64le(offset+i64(at)),u32le(n)
        part:=call(l,.Release_Download_Chunk,mem.ptr_to_bytes(&q)) or_return
        if len(part)!=n {return session_fail(l,.Corrupt)}
        copy(out[at:],part)
        at+=n
        if l.progress!=nil {
            sync.atomic_add(&l.progress.bytes,i64(n))
            sync.atomic_add(&l.progress.chunks,1)
        }
    }
    return .None
}

@(private)
release_stream :: proc(l:^Session,m:^kai.Release_Manifest,a:^kai.Release_Artifact,
                       out:[]u8,file:^os.File) -> kai.Error {
    h:blake3.Hasher
    progress_start(l,(int(a.size)+kai.FRAME_FILL-1)/kai.FRAME_FILL)
    buffer:[]u8
    if file!=nil {
        e:runtime.Allocator_Error
        if buffer,e=make([]u8,kai.FRAME_FILL);e!=nil {return .Out_Of_Memory}
    }
    defer delete(buffer)
    for at:=0;at<int(a.size); {
        part:=out[at:][:min(int(a.size)-at,kai.FRAME_FILL)] if file==nil else buffer[:min(int(a.size)-at,kai.FRAME_FILL)]
        release_read(l,m,a,i64(at),part) or_return
        blake3.update(&h,part)
        if file!=nil {
            n,e:=os.write(file,part)
            if e!=nil || n!=len(part) {return .Io}
        }
        at+=len(part)
    }
    if store.Hash(blake3.final(&h))!=a.digest {return session_fail(l,.Corrupt)}
    return .None
}

release_download :: proc(l:^Session,m:^kai.Release_Manifest,target:kai.Release_Target,
                         max_bytes:i64,allocator:=context.allocator) -> (
    bytes:[]u8,error:kai.Error,
) {
    a:=download_artifact(m,target,max_bytes) or_return
    out,me:=make([]u8,int(a.size),allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    defer if error!=.None {delete(out,allocator)}
    release_stream(l,m,a,out,nil) or_return
    return out,.None
}

// A failed download leaves any existing verified package untouched.
release_download_to_file :: proc(l:^Session,m:^kai.Release_Manifest,target:kai.Release_Target,
                                 path:string,max_bytes:i64) -> kai.Error {
    if path=="" || strings.contains(path,"\x00") {return .Invalid_Argument}
    a:=download_artifact(m,target,max_bytes) or_return
    nonce:[16]u8
    crypto.rand_bytes(nonce[:])
    buf:[32]u8
    temp:=strings.concatenate({path,".",kai.hex_text(nonce[:],buf[:])},context.temp_allocator)
    if temp=="" {return .Out_Of_Memory}
    file,e:=os.open(temp,{.Write,.Create,.Excl},{.Read_User,.Write_User})
    if e!=nil {return .Io}
    saved:=false
    defer {if !saved {os.remove(temp)}}
    {
        defer os.close(file)
        release_stream(l,m,a,nil,file) or_return
        if os.sync(file)!=nil {return .Io}
    }
    saved=os.rename(temp,path)==nil
    return saved?.None:.Io
}

release_rollback :: proc(l:^Session,game:kai.Game_Id,id:kai.Release_Id) -> kai.Error {
    if game=={} || id=={} {return .Invalid_Argument}
    q:=Release_Query{game,id}
    return release_write(l,.Release_Rollback,mem.ptr_to_bytes(&q))
}

release_list :: proc(l:^Session,game:kai.Game_Id) -> (
    head:kai.Release_Id,ids:[]kai.Release_Id,error:kai.Error,
) {
    if game=={} {return {},nil,.Invalid_Argument}
    g:=game
    reply:=call(l,.Release_List,g[:]) or_return
    r:=kai.Reader{data=reply}
    head=kai.read_value(&r,kai.Release_Id)
    n:=int(kai.read_value(&r,u16le))
    if n<1 || n>authority.RELEASES_MAX {return {},nil,session_fail(l,.Corrupt)}
    out,me:=make([]kai.Release_Id,n,context.temp_allocator)
    if me!=nil {return {},nil,.Out_Of_Memory}
    for &id,i in out {
        id=kai.read_value(&r,kai.Release_Id)
        if id=={} || slice.contains(out[:i],id) {return {},nil,session_fail(l,.Corrupt)}
    }
    if r.short || r.at!=len(reply) || !slice.contains(out,head) {
        return {},nil,session_fail(l,.Corrupt)
    }
    return head,out,.None
}
