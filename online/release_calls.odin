package online

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "mirai:std/blake3"
import "core:slice"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

// Asks, before anything is built or sent, whether this device may publish a game
// whose packages take size bytes in all. No_Space says why in l.why.
release_room :: proc(l:^remote.Session,game:Game_Id,size:i64) -> kai.Error {
    if game=={} || size<=0 {return .Invalid_Argument}
    q:struct #packed {game:Game_Id,size:i64le}={game,i64le(size)}
    return release_write(l,.Release_Room,mem.ptr_to_bytes(&q))
}

// Resume partial uploads after reconnecting. Completed uploads authorize the next
// commit on this connection. Other commits can reuse exact artifacts from the game head.
release_upload_begin :: proc(l:^remote.Session,digest:store.Hash,size:i64) -> (
    offset:i64,sealed:bool,error:kai.Error,
) {
    if digest=={} || size<=0 || size>RELEASE_BYTES_MAX {return 0,false,.Invalid_Argument}
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,digest)
    kai.write_value(&w,i64le(size))
    reply:=send(l,.Release_Upload_Begin,&w) or_return
    r:=kai.Reader{data=reply}
    at:=i64(kai.read_value(&r,i64le))
    done:=kai.read_value(&r,u8)
    if r.short || r.at!=len(reply) || at<0 || at>size || done>1 || done==1 && at!=size {
        return 0,false,remote.session_fail(l,.Corrupt)
    }
    return at,done==1,.None
}

@(private)
release_write :: proc(l:^remote.Session,kind:Msg,body:[]u8=nil,more:[]u8=nil) -> kai.Error {
    id:=ask(l,kind,body,more) or_return
    reply:=remote.answer_wait(l,id) or_return
    if len(reply)!=0 {return remote.session_fail(l,.Corrupt)}
    return .None
}

release_upload_chunk :: proc(l:^remote.Session,offset:i64,bytes:[]u8) -> kai.Error {
    if offset<0 || len(bytes)==0 || len(bytes)>RELEASE_CHUNK {return .Invalid_Argument}
    at:=i64le(offset)
    return release_write(l,.Release_Upload_Chunk,mem.ptr_to_bytes(&at),bytes)
}

// Has the server take bytes from another package the account sealed instead, at
// from in it. false: they are not the same there, and have to be sent.
release_upload_copy :: proc(l:^remote.Session,source:store.Hash,from,offset:i64,bytes:[]u8) -> (copied:bool,error:kai.Error) {
    if from<0 || offset<0 || len(bytes)==0 || len(bytes)>RELEASE_COPY {return false,.Invalid_Argument}
    q:struct #packed {source:store.Hash,from,offset:i64le,size:u32le,digest:store.Hash}
    q={source,i64le(from),i64le(offset),u32le(len(bytes)),store.address_of_bytes(bytes)}
    reply:=call(l,.Release_Upload_Copy,mem.ptr_to_bytes(&q)) or_return
    if len(reply)!=1 || reply[0]>1 {return false,remote.session_fail(l,.Corrupt)}
    return reply[0]==1,.None
}

release_upload_finish :: proc(l:^remote.Session) -> kai.Error {
    return release_write(l,.Release_Upload_Finish)
}

// Commit independently when a build streamed its packages through the upload calls.
release_commit :: proc(l:^remote.Session,m:^Release_Manifest) -> kai.Error {
    manifest:=release_manifest_encode(m) or_return
    if m.signing_key!=l.identity.key {return .Unauthorized}
    return release_write(l,.Release_Commit,manifest)
}

// Empty slots reuse exact head artifacts or retry an already committed manifest.
release_publish :: proc(l:^remote.Session,m:^Release_Manifest,packages:[][]u8) -> kai.Error {
    release_manifest_verify(m) or_return
    if m.signing_key!=l.identity.key {return .Unauthorized}
    if len(packages)!=int(m.artifact_count) {return .Invalid_Argument}
    held:=release_held(l,m.game_id) or_return
    defer delete(held)
    for bytes,i in packages {
        if len(bytes)>0 {release_upload(l,&m.artifacts[i],{bytes=bytes},&held) or_return}
    }
    return release_commit(l,m)
}

// release_publish with the packages read from files, whatever their size. An
// empty path is an empty slot. sent adds up the bytes the server did not have.
release_publish_file :: proc(l:^remote.Session,m:^Release_Manifest,paths:[]string,
                             sent:^i64=nil) -> kai.Error {
    release_manifest_verify(m) or_return
    if m.signing_key!=l.identity.key {return .Unauthorized}
    if len(paths)!=int(m.artifact_count) {return .Invalid_Argument}
    held:=release_held(l,m.game_id) or_return
    defer delete(held)
    for path,i in paths {
        if path=="" {continue}
        file,e:=os.open(path)
        if e!=nil {return .Io}
        defer os.close(file)
        release_upload(l,&m.artifacts[i],{file=file},&held,sent) or_return
    }
    return release_commit(l,m)
}

// A package in memory or in a file.
@(private)
Package :: struct {bytes:[]u8,file:^os.File}

// Bytes at offset, borrowed until the next read or read into buffer. nil when they are not there.
@(private)
package_read :: proc(p:Package,offset:i64,buffer:[]u8) -> []u8 {
    if p.file==nil {
        if offset>i64(len(p.bytes)-len(buffer)) {return nil}
        return p.bytes[offset:][:len(buffer)]
    }
    n,e:=os.read_at(p.file,buffer,offset)
    return buffer if n==len(buffer) && (e==nil || e==.EOF) else nil
}

RELEASE_WINDOW :: 8 // chunks of a package on their way to the server

// Continues where the server has come to. What held says it has is copied there,
// and only the rest is sent; the package is in held afterwards.
@(private)
release_upload :: proc(l:^remote.Session,a:^Release_Artifact,p:Package,held:^Release_Held,
                       sent:^i64=nil) -> (error:kai.Error) {
    size:=i64(a.size)
    buffer,me:=make([]u8,RELEASE_COPY)
    if me!=nil {return .Out_Of_Memory}
    defer delete(buffer)
    actual:=i64(len(p.bytes))
    if p.file!=nil {
        se:os.Error
        if actual,se=os.file_size(p.file);se!=nil {return .Io}
    }
    if actual!=size {return .Corrupt}
    h:blake3.Hasher
    for at:i64=0;at<size; {
        part:=package_read(p,at,buffer[:min(size-at,i64(len(buffer)))])
        if part==nil {return .Io}
        blake3.update(&h,part)
        at+=i64(len(part))
    }
    if store.Hash(blake3.final(&h))!=a.digest {return .Corrupt}
    at,sealed:=release_upload_begin(l,a.digest,size) or_return
    parts:=package_parts(p,size) or_return
    defer delete(parts)
    defer if error==.None {
        for part in parts {if part.address not_in held {held[part.address]={a.digest,part.offset,part.size}}}
    }
    if sealed {return .None}
    runs:=release_runs(held^,parts) or_return
    defer delete(runs)
    remote.progress_start(l,int((size-at+RELEASE_CHUNK-1)/RELEASE_CHUNK))
    flights:[RELEASE_WINDOW]u32
    first,flying:=0,0
    settle :: proc(l:^remote.Session,flights:^[RELEASE_WINDOW]u32,first,flying:^int,keep:int) -> kai.Error {
        for flying^>keep {
            id:=flights[first^]
            first^=(first^+1)%RELEASE_WINDOW
            flying^-=1
            body:=remote.answer_wait(l,id) or_return
            if len(body)!=0 {return remote.session_fail(l,.Corrupt)}
            if l.progress!=nil {sync.atomic_add(&l.progress.chunks,1)}
        }
        return .None
    }
    // The first failure is the one to tell of; the session goes on after the rest is answered.
    defer if error!=.None && flying>0 {
        said:[size_of(l.why_bytes)]u8
        refusal,n:=l.refusal,copy(said[:],l.why)
        for flying>0 {_=settle(l,&flights,&first,&flying,flying-1)}
        l.refusal,l.why=refusal,string(l.why_bytes[:copy(l.why_bytes[:],said[:n])])
    }
    k:=0
    for at<size {
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return remote.session_fail(l,.Unreachable)}
        for k<len(runs) && runs[k].to+runs[k].size<=at {k+=1}
        end:=size
        if k<len(runs) {
            run:=&runs[k]
            if run.to<=at {
                settle(l,&flights,&first,&flying,0) or_return
                n:=min(run.to+run.size-at,RELEASE_COPY)
                part:=package_read(p,at,buffer[:n])
                if part==nil {return .Io}
                copied:=release_upload_copy(l,run.source,run.from+at-run.to,at,part) or_return
                if copied {
                    at+=n
                    if l.progress!=nil {
                        sync.atomic_add(&l.progress.chunks,(n+RELEASE_CHUNK-1)/RELEASE_CHUNK)
                        sync.atomic_add(&l.progress.bytes,n)
                    }
                    continue
                }
                // Not the same bytes after all: this range is sent as any other.
                run.from+=at+n-run.to
                run.size-=at+n-run.to
                run.to=at+n
                end=run.to
            } else {end=run.to}
        }
        for at<end {
            settle(l,&flights,&first,&flying,RELEASE_WINDOW-1) or_return
            n:=min(end-at,RELEASE_CHUNK)
            part:=package_read(p,at,buffer[:n])
            if part==nil {return .Io}
            place:=i64le(at)
            flights[(first+flying)%RELEASE_WINDOW]=ask(l,.Release_Upload_Chunk,
                                                       mem.ptr_to_bytes(&place),part) or_return
            flying+=1
            at+=n
            if l.progress!=nil {sync.atomic_add(&l.progress.bytes,n)}
            if sent!=nil {sent^+=n}
            if l.cancel!=nil && sync.atomic_load(l.cancel) {return remote.session_fail(l,.Unreachable)}
        }
    }
    settle(l,&flights,&first,&flying,0) or_return
    return release_upload_finish(l)
}

// Where the server has the frame of a chunk: in which package of the account, and
// where in it.
@(private)
Release_Place :: struct {source:store.Hash,offset,size:i64}
@(private)
Release_Held :: map[store.Hash]Release_Place

// What the current release of the game holds, for every system: another one's
// package has the same assets.
@(private)
release_held :: proc(l:^remote.Session,game:Game_Id) -> (held:Release_Held,error:kai.Error) {
    held=make(Release_Held)
    defer if error!=.None {delete(held)}
    from,e:=release_get(l,game)
    #partial switch e {
    case .None:
    case .Missing,.Unauthorized,.Version: return held,.None
    case: return held,e
    }
    for &old in from.artifacts[:from.artifact_count] {
        head:[size_of(Release_Header)]u8
        if i64(old.size)<size_of(head) {continue}
        release_read(l,&from,&old,0,head[:]) or_return
        tree,table,le:=release_layout(head[:],i64(old.size))
        if le!=.None {continue}
        ends,me:=make([]u8,int(tree+table))
        if me!=nil {return held,.Out_Of_Memory}
        defer delete(ends)
        release_read(l,&from,&old,0,ends[:tree]) or_return
        if table>0 {release_read(l,&from,&old,i64(old.size)-table,ends[tree:]) or_return}
        parts,pe:=release_parts(ends[:tree],ends[tree:],i64(old.size))
        defer delete(parts)
        if pe==.Out_Of_Memory {return held,pe}
        for part in parts {if part.address not_in held {held[part.address]={old.digest,part.offset,part.size}}}
    }
    return held,.None
}

// The frames of a package; none of one that is no archive.
@(private)
package_parts :: proc(p:Package,size:i64) -> (parts:[]Release_Part,error:kai.Error) {
    head:[size_of(Release_Header)]u8
    if size<size_of(head) {return}
    start:=package_read(p,0,head[:])
    if start==nil {return nil,.Io}
    tree,table,le:=release_layout(start,size)
    if le!=.None {return}
    ends,me:=make([]u8,int(tree+table))
    if me!=nil {return nil,.Out_Of_Memory}
    defer delete(ends)
    x,y:=package_read(p,0,ends[:tree]),package_read(p,size-table,ends[tree:])
    if x==nil || y==nil && table>0 {return nil,.Io}
    pe:kai.Error
    parts,pe=release_parts(x,y,size)
    return parts,pe==.Out_Of_Memory?pe:.None
}

// Bytes at to in a new package that are at from in one the server has.
@(private)
Release_Run :: struct {source:store.Hash,from,to,size:i64}

// A shorter run of held bytes is sent: a copy takes a round trip of its own.
@(private)
RELEASE_RUN_MIN :: 32<<10

// What the server has of a package, in the order of its places there.
@(private)
release_runs :: proc(held:Release_Held,parts:[]Release_Part) -> (runs:[dynamic]Release_Run,error:kai.Error) {
    for part in parts {
        at,found:=held[part.address]
        if !found || at.size!=part.size {continue}
        if n:=len(runs);n>0 {
            last:=&runs[n-1]
            if last.source==at.source && last.to+last.size==part.offset && last.from+last.size==at.offset {
                last.size+=part.size
                continue
            }
            if last.size<RELEASE_RUN_MIN {pop(&runs)}
        }
        if _,ae:=append(&runs,Release_Run{at.source,at.offset,part.offset,part.size});ae!=nil {
            delete(runs)
            return nil,.Out_Of_Memory
        }
    }
    if n:=len(runs);n>0 && runs[n-1].size<RELEASE_RUN_MIN {pop(&runs)}
    return
}

@(private)
Release_Query :: struct #packed {
    game:Game_Id,
    id:Release_Id,
}

release_get :: proc(l:^remote.Session,game:Game_Id,id:Release_Id={}) -> (
    manifest:Release_Manifest,error:kai.Error,
) {
    if game=={} {return {},.Invalid_Argument}
    q:=Release_Query{game,id}
    bytes:=call(l,.Release_Resolve,mem.ptr_to_bytes(&q)) or_return
    m,e:=release_manifest_decode(bytes)
    if e==.Version {return {},e}
    if e!=.None {return {},remote.session_fail(l,e)}
    if m.game_id!=game || id!={} && id!=m.release_id {return {},remote.session_fail(l,.Corrupt)}
    return m,.None
}

// Takes a game of this account out of the server, with all its releases. With the
// operator's secret, anyone's, whose id stays barred until allow lifts it.
release_remove :: proc(l:^remote.Session,game:Game_Id,operator:=[32]u8{},allow:=false) -> kai.Error {
    if game=={} {return .Invalid_Argument}
    q:struct #packed {game:Game_Id,operator:[32]u8,allow:u8}={game,operator,u8(allow)}
    return release_write(l,.Release_Remove,mem.ptr_to_bytes(&q))
}

// Reads ranges of a package ({offset, size}, ascending) from the server's bucket,
// each part checked, and gives them to keep in no order and from several threads.
// What it does not give, all of it on a server with no bucket, is the caller's to
// read with release_read.
release_read_direct :: proc(l:^remote.Session,m:^Release_Manifest,a:^Release_Artifact,spans:[][2]i64,
                            data:rawptr,keep:proc(data:rawptr,offset:i64,bytes:[]u8) -> bool) -> kai.Error {
    q:struct #packed {game:Game_Id,id:Release_Id,target:Release_Target}={m.game_id,m.release_id,a.target}
    rest:=make([dynamic][2]i64,context.temp_allocator)
    append(&rest,..spans)
    for at:=0;at<len(rest); {
        asked:=rest[at:min(len(rest),at+RELEASE_SPANS)]
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,q)
        kai.write_value(&w,u16le(len(asked)))
        for span in asked {kai.write_value(&w,Release_Span{u64le(span[0]),u64le(span[1])})}
        answer:=send(l,.Release_Locate,&w) or_return
        end,ok:=remote.located_read(l,answer,data,keep) or_return
        if !ok || end<=rest[at][0] {return .None}
        // An answer that filled up says no more past its last part.
        for at<len(rest) && rest[at][0]+rest[at][1]<=end {at+=1}
        if at<len(rest) && rest[at][0]<end {rest[at]={end,rest[at][0]+rest[at][1]-end}}
    }
    return .None
}

@(private)
download_artifact :: proc(m:^Release_Manifest,target:Release_Target,max_bytes:i64) -> (
    artifact:^Release_Artifact,error:kai.Error,
) {
    release_manifest_verify(m) or_return
    for &a in m.artifacts[:m.artifact_count] {
        if a.target!=target {continue}
        if i64(a.size)>max_bytes {return nil,.Too_Large}
        return &a,.None
    }
    return nil,.Missing
}

// Bytes [offset, offset+len(out)) of a target's artifact, in requests of at most FRAME_FILL.
// The caller checks them: against the artifact's digest or the addresses of its tree.
release_read :: proc(l:^remote.Session,m:^Release_Manifest,a:^Release_Artifact,offset:i64,
                     out:[]u8) -> kai.Error {
    if offset<0 || i64(len(out))>i64(a.size) || offset>i64(a.size)-i64(len(out)) {return .Invalid_Argument}
    q:struct #packed {game:Game_Id,id:Release_Id,target:Release_Target,offset:i64le,size:u32le}
    q.game,q.id,q.target=m.game_id,m.release_id,a.target
    for at:=0;at<len(out); {
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return .Unreachable}
        n:=min(len(out)-at,kai.FRAME_FILL)
        q.offset,q.size=i64le(offset+i64(at)),u32le(n)
        part:=call(l,.Release_Download_Chunk,mem.ptr_to_bytes(&q)) or_return
        if len(part)!=n {return remote.session_fail(l,.Corrupt)}
        copy(out[at:],part)
        at+=n
        if l.progress!=nil {
            sync.atomic_add(&l.progress.bytes,i64(n))
            sync.atomic_add(&l.progress.chunks,1)
        }
    }
    return .None
}

// The bytes of an artifact into out or, from at on, into file. h has taken in
// what is before at. The digest is still to be compared.
@(private)
release_stream :: proc(l:^remote.Session,m:^Release_Manifest,a:^Release_Artifact,h:^blake3.Hasher,
                       out:[]u8,file:^os.File=nil,at:i64=0) -> kai.Error {
    at,size:=at,i64(a.size)
    remote.progress_start(l,int((size-at+kai.FRAME_FILL-1)/kai.FRAME_FILL))
    buffer:[]u8
    if file!=nil {
        e:runtime.Allocator_Error
        if buffer,e=make([]u8,kai.FRAME_FILL);e!=nil {return .Out_Of_Memory}
    }
    defer delete(buffer)
    for at<size {
        n:=min(size-at,kai.FRAME_FILL)
        part:=out[at:][:n] if file==nil else buffer[:n]
        release_read(l,m,a,at,part) or_return
        blake3.update(h,part)
        if file!=nil {
            written,e:=os.write_at(file,part,at)
            if e!=nil || written!=len(part) {return .Io}
        }
        at+=n
    }
    return .None
}

release_download :: proc(l:^remote.Session,m:^Release_Manifest,target:Release_Target,
                         max_bytes:i64,allocator:=context.allocator) -> (
    bytes:[]u8,error:kai.Error,
) {
    a:=download_artifact(m,target,max_bytes) or_return
    out,me:=make([]u8,int(a.size),allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    defer if error!=.None {delete(out,allocator)}
    h:blake3.Hasher
    release_stream(l,m,a,&h,out) or_return
    if store.Hash(blake3.final(&h))!=a.digest {return nil,remote.session_fail(l,.Corrupt)}
    return out,.None
}

// Where a download of an artifact to path keeps what has come so far; "" when memory ran out.
release_part_path :: proc(a:^Release_Artifact,path:string,allocator:=context.temp_allocator) -> string {
    buf:[32]u8
    part,e:=strings.concatenate({path,".",kai.hex_text(a.digest[:16],buf[:]),".part"},allocator)
    return e==nil?part:""
}

// Downloads beside path and replaces it once the whole package is there and
// verified. A download that was cut off continues where it ended, the bytes on
// disk read again. Any other failure than of the digest keeps them for that.
release_download_to_file :: proc(l:^remote.Session,m:^Release_Manifest,target:Release_Target,
                                 path:string,max_bytes:i64) -> kai.Error {
    if path=="" || strings.contains(path,"\x00") {return .Invalid_Argument}
    a:=download_artifact(m,target,max_bytes) or_return
    temp:=release_part_path(a,path)
    if temp=="" {return .Out_Of_Memory}
    if info,e:=os.lstat(temp,context.temp_allocator);e==nil && info.type!=.Regular {return .Io}
    {
        file,e:=os.open(temp,{.Read,.Write,.Create},{.Read_User,.Write_User})
        if e!=nil {return .Io}
        defer os.close(file)
        for {
            h:blake3.Hasher
            at:=release_resume(file,i64(a.size),&h) or_return
            release_stream(l,m,a,&h,nil,file,at) or_return
            if store.Hash(blake3.final(&h))==a.digest {break}
            if os.truncate(file,0)!=nil {return .Io}
            if at>0 {continue} // what was on disk may be the damaged part
            os.remove(temp)
            return remote.session_fail(l,.Corrupt)
        }
        if os.sync(file)!=nil {return .Io}
    }
    return os.rename(temp,path)==nil?.None:.Io
}

// How much of a download of size bytes file holds, taken in by h.
@(private)
release_resume :: proc(file:^os.File,size:i64,h:^blake3.Hasher) -> (at:i64,error:kai.Error) {
    held,e:=os.file_size(file)
    if e!=nil {return 0,.Io}
    if held>size {
        if os.truncate(file,0)!=nil {return 0,.Io}
        held=0
    }
    buffer,me:=make([]u8,1<<20)
    if me!=nil {return 0,.Out_Of_Memory}
    defer delete(buffer)
    for at<held {
        part:=buffer[:min(held-at,i64(len(buffer)))]
        n,re:=os.read_at(file,part,at)
        if n!=len(part) || re!=nil && re!=.EOF {return 0,.Io}
        blake3.update(h,part)
        at+=i64(n)
    }
    return at,.None
}

release_rollback :: proc(l:^remote.Session,game:Game_Id,id:Release_Id) -> kai.Error {
    if game=={} || id=={} {return .Invalid_Argument}
    q:=Release_Query{game,id}
    return release_write(l,.Release_Rollback,mem.ptr_to_bytes(&q))
}

release_list :: proc(l:^remote.Session,game:Game_Id) -> (
    head:Release_Id,ids:[]Release_Id,error:kai.Error,
) {
    if game=={} {return {},nil,.Invalid_Argument}
    g:=game
    reply:=call(l,.Release_List,g[:]) or_return
    r:=kai.Reader{data=reply}
    head=kai.read_value(&r,Release_Id)
    n:=int(kai.read_value(&r,u16le))
    if n<1 || n>RELEASES_MAX {return {},nil,remote.session_fail(l,.Corrupt)}
    out,me:=make([]Release_Id,n,context.temp_allocator)
    if me!=nil {return {},nil,.Out_Of_Memory}
    for &id,i in out {
        id=kai.read_value(&r,Release_Id)
        if id=={} || slice.contains(out[:i],id) {return {},nil,remote.session_fail(l,.Corrupt)}
    }
    if r.short || r.at!=len(reply) || !slice.contains(out,head) {
        return {},nil,remote.session_fail(l,.Corrupt)
    }
    return head,out,.None
}
