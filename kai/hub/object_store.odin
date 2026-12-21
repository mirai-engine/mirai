package hub

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:store"

// A digest alone is not a grant. A publisher must have supplied the bytes
// even if another publisher has an identical (possibly private) package.
Object_Key :: struct {owner:kai.Key,digest:store.Hash}

// put consumes a verified staging file on success. get fills one exact range.
// head reports Missing separately from a storage failure. size counts sealed bytes.
Object_Store :: struct {
    data:rawptr,
    put:proc(data:rawptr,key:Object_Key,staged:string) -> kai.Error,
    get:proc(data:rawptr,key:Object_Key,offset:i64,out:[]u8) -> kai.Error,
    head:proc(data:rawptr,key:Object_Key) -> (size:i64,error:kai.Error),
    remove:proc(data:rawptr,key:Object_Key) -> kai.Error,
    size:proc(data:rawptr) -> (bytes:i64,error:kai.Error),
    presign_get:proc(data:rawptr,key:Object_Key,expires_seconds:i64,filename:="",
                     allocator:=context.temp_allocator) -> (url:string,error:kai.Error),
    close:proc(data:rawptr),
}

@(private)
object_dir :: proc(sv:^Server,staging:=false) -> string {
    return strings.concatenate({sv.root,staging?"/releases/uploads":"/releases/objects"},
                               context.temp_allocator)
}

@(private)
object_path :: proc(sv:^Server,key:Object_Key,staging:=false) -> string {
    return strings.concatenate({object_dir(sv,staging),"/",id_text(key.owner),"-",
                                id_text(key.digest)},context.temp_allocator)
}

@(private)
object_stat :: proc(path:string) -> (size:i64,error:kai.Error) {
    info,e:=os.lstat(path,context.temp_allocator)
    if e==nil {
        if info.type!=.Regular {return 0,.Io}
        return info.size,.None
    }
    if code,ok:=e.(os.General_Error);ok && code==.Not_Exist {return 0,.Missing}
    return 0,.Io
}

@(private)
directory_bytes :: proc(path:string) -> (bytes:i64,error:kai.Error) {
    files,e:=os.read_all_directory_by_path(path,context.temp_allocator)
    if e!=nil {
        if code,ok:=e.(os.General_Error);ok && code==.Not_Exist {return 0,.None}
        return 0,.Io
    }
    for x in files {
        if x.size<0 || x.size>max(i64)-bytes {return 0,.Io}
        bytes+=x.size
    }
    return
}

@(private)
object_read :: proc(path:string,offset:i64,out:[]u8) -> kai.Error {
    f,e:=os.open(path)
    if e!=nil {return .Io}
    defer os.close(f)
    for done:=0;done<len(out); {
        n,re:=os.read_at(f,out[done:],offset+i64(done))
        if n<=0 || re!=nil && re!=.EOF {return .Io}
        done+=n
    }
    return .None
}

@(private)
local_objects :: proc(sv:^Server) -> Object_Store {
    put :: proc(data:rawptr,key:Object_Key,staged:string) -> kai.Error {
        sv:=(^Server)(data)
        dir:=object_dir(sv)
        if os.make_directory_all(dir)!=nil && !os.is_dir(dir) {return .Io}
        if os.rename(staged,object_path(sv,key))!=nil || !base.folder_sync(dir) ||
           !base.folder_sync(strings.concatenate({sv.root,"/releases"},context.temp_allocator)) ||
           !base.folder_sync(sv.root) {return .Io}
        return .None
    }
    get :: proc(data:rawptr,key:Object_Key,offset:i64,out:[]u8) -> kai.Error {
        return object_read(object_path((^Server)(data),key),offset,out)
    }
    head :: proc(data:rawptr,key:Object_Key) -> (i64,kai.Error) {
        return object_stat(object_path((^Server)(data),key))
    }
    remove :: proc(data:rawptr,key:Object_Key) -> kai.Error {
        return os.remove(object_path((^Server)(data),key))==nil?.None:.Io
    }
    size :: proc(data:rawptr) -> (i64,kai.Error) {
        return directory_bytes(object_dir((^Server)(data)))
    }
    return {data=sv,put=put,get=get,head=head,remove=remove,size=size}
}

@(private)
Catalog_Assets :: struct {cover,about:[]u8}

// The same bounded read verifies a staging file, a commit and an offline restore.
@(private)
object_verify :: proc(s:^Object_Store,key:Object_Key,size:i64,staged:="",catalog:^Catalog_Assets=nil) -> kai.Error {
    actual:i64
    if staged!="" {
        actual=object_stat(staged) or_return
    } else {
        actual=s.head(s.data,key) or_return
    }
    if size<=0 || actual!=size {return .Corrupt}
    buffer,e:=make([]u8,int(min(size,1<<20)),context.allocator)
    if e!=nil {return .Out_Of_Memory}
    defer delete(buffer)
    h:blake3.Hasher
    files:[2]kai.Catalog_File
    for offset:i64=0;offset<size; {
        bytes:=buffer[:min(i64(len(buffer)),size-offset)]
        if staged!="" {
            object_read(staged,offset,bytes) or_return
        } else {
            s.get(s.data,key,offset,bytes) or_return
        }
        if catalog!=nil {
            for target,i in ([2]^[]u8{&catalog.cover,&catalog.about}) {
                path:=i==0?kai.RELEASE_COVER:kai.RELEASE_ABOUT
                file:=&files[i]
                if offset==0 && len(target^)==0 {
                    file^=kai.release_catalog_file(bytes,path)
                    if file.offset>size-i64(file.size) {file^={}}
                }
                if file.size==0 {continue}
                start:=max(offset,file.offset)
                end:=min(offset+i64(len(bytes)),file.offset+i64(file.size))
                if start>=end {continue}
                if start==file.offset {
                    buf,err:=make([]u8,file.size,context.temp_allocator)
                    if err!=nil {return .Out_Of_Memory}
                    target^=buf
                }
                copy(target^[start-file.offset:],bytes[start-offset:end-offset])
                if end==file.offset+i64(file.size) && !kai.catalog_file_valid(path,target^) {target^=nil}
            }
        }
        blake3.update(&h,bytes)
        offset+=i64(len(bytes))
    }
    return store.Hash(blake3.final(&h))==key.digest?.None:.Corrupt
}

// Scan only canonical staging names. The release lock protects quota and in-flight seals.
@(private)
staging_scan :: proc(sv:^Server,cutoff:i64=0) -> (bytes:i64,error:kai.Error) {
    files,e:=os.read_all_directory_by_path(object_dir(sv,true),context.temp_allocator)
    if e!=nil {
        if code,ok:=e.(os.General_Error);ok && code==.Not_Exist {return}
        return 0,.Io
    }
    for x in files {
        key:Object_Key
        if x.type!=.Regular || len(x.name)!=129 || x.name[64]!='-' ||
           !kai.hex_parse(x.name[:64],key.owner[:]) ||
           !kai.hex_parse(x.name[65:],key.digest[:]) ||
           x.size<0 || x.size>max(i64)-bytes {return 0,.Io}
        if cutoff>0 && time.to_unix_seconds(x.modification_time)<=cutoff &&
           !sv.sealing[key] && os.remove(object_path(sv,key,true))==nil {continue}
        bytes+=x.size
        usage:=sv.staged[key.owner]
        usage.bytes+=x.size
        usage.files+=1
        sv.staged[key.owner]=usage
    }
    return
}

@(private)
s3_release_key :: proc(c:^S3_Client,key:Object_Key) -> string {
    return fmt.tprintf("%s/releases/%s-%s",c.cfg.prefix,id_text(key.owner),id_text(key.digest))
}

s3_objects :: proc(sv:^Server,cfg:S3_Config) -> (Object_Store,bool) {
    if !s3_init(&sv.s3,cfg) {return {},false}
    put :: proc(data:rawptr,key:Object_Key,staged:string) -> kai.Error {
        c:=(^S3_Client)(data)
        _=s3_request(c,"PUT",s3_release_key(c,key),file=staged) or_return
        return os.remove(staged)==nil?.None:.Io
    }
    get :: proc(data:rawptr,key:Object_Key,offset:i64,out:[]u8) -> kai.Error {
        c:=(^S3_Client)(data)
        _=s3_request(c,"GET",s3_release_key(c,key),offset,out) or_return
        return .None
    }
    head :: proc(data:rawptr,key:Object_Key) -> (i64,kai.Error) {
        c:=(^S3_Client)(data)
        return s3_request(c,"HEAD",s3_release_key(c,key))
    }
    remove :: proc(data:rawptr,key:Object_Key) -> kai.Error {
        c:=(^S3_Client)(data)
        _=s3_request(c,"DELETE",s3_release_key(c,key)) or_return
        return .None
    }
    size :: proc(data:rawptr) -> (i64,kai.Error) {
        return s3_bytes((^S3_Client)(data),"releases")
    }
    presign :: proc(data:rawptr,key:Object_Key,expires_seconds:i64,filename:="",
                    allocator:=context.temp_allocator) -> (string,kai.Error) {
        c:=(^S3_Client)(data)
        return s3_presign_get(c,s3_release_key(c,key),expires_seconds,filename,allocator)
    }
    close :: proc(data:rawptr) {(^S3_Client)(data)^={}}
    return {data=&sv.s3,put=put,get=get,head=head,remove=remove,size=size,
            presign_get=presign,close=close},true
}

@(private)
objects_open :: proc(sv:^Server,cfg:S3_Config) -> bool {
    if cfg=={} {sv.objects=local_objects(sv);return true}
    ok:bool
    sv.objects,ok=s3_objects(sv,cfg)
    return ok
}
