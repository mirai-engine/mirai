package hub

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:store"

// Where the server keeps sealed bytes by name: a folder of its disk, or a bucket
// that speaks S3 (R2). What is written never changes: a name stands for its
// bytes from its first put until it is deleted. Every backend passes one suite
// (backend_conformance_test.odin), which is what a new one is written against.

Blob :: struct {
    name:string,
    size:i64,
    modified:i64, // Unix seconds
}

Blob_Backend :: struct {
    data:rawptr,
    // Keeps the file at staged as name and takes it away. A name that holds the
    // same bytes already is a success, and one that holds others is Corrupt.
    put:proc(data:rawptr,name,staged:string) -> kai.Error,
    // Fills out with the bytes from offset on: all of them or an error.
    get_range:proc(data:rawptr,name:string,offset:i64,out:[]u8) -> kai.Error,
    // Its size; Missing apart from a storage that fails.
    head:proc(data:rawptr,name:string) -> (size:i64,error:kai.Error),
    // Leaves no such name: one that is not there is a success.
    delete:proc(data:rawptr,name:string) -> kai.Error,
    // What is in a folder of names (it ends in '/'), in no order; none when there is no such folder.
    list:proc(data:rawptr,folder:string,allocator:=context.temp_allocator) -> (blobs:[]Blob,error:kai.Error),
    // A URL anyone reads name with, whole or by ranges, for seconds (0: the
    // backend's own time); filename: what a browser saves it as. nil where the
    // server itself serves the bytes.
    presign_read:proc(data:rawptr,name:string,seconds:i64,filename:="",allocator:=context.temp_allocator) -> (url:string,error:kai.Error),
    // A URL that puts name once, with the header If-None-Match: *. nil as above.
    presign_write:proc(data:rawptr,name:string,seconds:i64,allocator:=context.temp_allocator) -> (url:string,error:kai.Error),
}

// The bytes in a folder of names.
blobs_bytes :: proc(b:^Blob_Backend,folder:string) -> (bytes:i64,error:kai.Error) {
    blobs:=b.list(b.data,folder) or_return
    for x in blobs {
        if x.size<0 || x.size>max(i64)-bytes {return 0,.Io}
        bytes+=x.size
    }
    return
}

// --- A folder of the disk ---

Disk_Blobs :: struct {root:string}

disk_blobs :: proc(d:^Disk_Blobs) -> Blob_Backend {
    path :: proc(data:rawptr,name:string) -> string {
        return strings.concatenate({(^Disk_Blobs)(data).root,"/",name},context.temp_allocator)
    }
    put :: proc(data:rawptr,name,staged:string) -> kai.Error {
        if !s3_valid_key(name) {return .Invalid_Argument}
        root,to:=(^Disk_Blobs)(data).root,path(data,name)
        size,e:=object_stat(to)
        if e==.None {
            if n:=object_stat(staged) or_return;n!=size {return .Corrupt}
            held:=file_digest(to,size) or_return
            if held!=(file_digest(staged,size) or_return) {return .Corrupt}
            return os.remove(staged)==nil?.None:.Io
        }
        if e!=.Missing {return e}
        folder:=to[:strings.last_index_byte(to,'/')]
        if os.make_directory_all(folder)!=nil {return .Io}
        if os.rename(staged,to)!=nil {return .Io}
        // Durable with the folders a first put makes.
        for at:=folder;len(at)>=len(root);at=at[:max(0,strings.last_index_byte(at,'/'))] {
            if !base.folder_sync(at) {return .Io}
        }
        return .None
    }
    get_range :: proc(data:rawptr,name:string,offset:i64,out:[]u8) -> kai.Error {
        if !s3_valid_key(name) || offset<0 || len(out)==0 || offset>max(i64)-i64(len(out)) {return .Invalid_Argument}
        size:=object_stat(path(data,name)) or_return
        if offset+i64(len(out))>size {return .Io}
        return object_read(path(data,name),offset,out)
    }
    head :: proc(data:rawptr,name:string) -> (i64,kai.Error) {
        if !s3_valid_key(name) {return 0,.Invalid_Argument}
        return object_stat(path(data,name))
    }
    remove :: proc(data:rawptr,name:string) -> kai.Error {
        if !s3_valid_key(name) {return .Invalid_Argument}
        _,e:=object_stat(path(data,name))
        if e==.Missing {return .None}
        if e!=.None {return e}
        return os.remove(path(data,name))==nil?.None:.Io
    }
    list :: proc(data:rawptr,folder:string,allocator:=context.temp_allocator) -> ([]Blob,kai.Error) {
        if !strings.has_suffix(folder,"/") || !s3_valid_key(folder[:len(folder)-1]) {return nil,.Invalid_Argument}
        files,e:=os.read_all_directory_by_path(path(data,folder[:len(folder)-1]),context.temp_allocator)
        if e!=nil {
            if code,ok:=e.(os.General_Error);ok && code==.Not_Exist {return nil,.None}
            return nil,.Io
        }
        out,me:=make([dynamic]Blob,0,len(files),allocator)
        if me!=nil {return nil,.Out_Of_Memory}
        for f in files {
            if f.type!=.Regular {continue}
            name,ne:=strings.concatenate({folder,f.name},allocator)
            if ne!=nil {return nil,.Out_Of_Memory}
            append(&out,Blob{name,f.size,time.to_unix_seconds(f.modification_time)})
        }
        return out[:],.None
    }
    return {data=d,put=put,get_range=get_range,head=head,delete=remove,list=list}
}

@(private)
file_digest :: proc(path:string,size:i64) -> (digest:store.Hash,error:kai.Error) {
    buffer,e:=make([]u8,int(min(max(size,1),1<<20)),context.allocator)
    if e!=nil {return {},.Out_Of_Memory}
    defer delete(buffer)
    h:blake3.Hasher
    for at:i64=0;at<size; {
        part:=buffer[:min(i64(len(buffer)),size-at)]
        object_read(path,at,part) or_return
        blake3.update(&h,part)
        at+=i64(len(part))
    }
    return store.Hash(blake3.final(&h)),.None
}

// --- A bucket ---

// Names are under the prefix of c.cfg, which the bucket may share.
s3_blobs :: proc(c:^S3_Client) -> Blob_Backend {
    key :: proc(data:rawptr,name:string) -> string {
        if !s3_valid_key(name) {return ""}
        return fmt.tprintf("%s/%s",(^S3_Client)(data).cfg.prefix,name)
    }
    put :: proc(data:rawptr,name,staged:string) -> kai.Error {
        _=s3_request((^S3_Client)(data),"PUT",key(data,name),file=staged) or_return
        return os.remove(staged)==nil?.None:.Io
    }
    get_range :: proc(data:rawptr,name:string,offset:i64,out:[]u8) -> kai.Error {
        _=s3_request((^S3_Client)(data),"GET",key(data,name),offset,out) or_return
        return .None
    }
    head :: proc(data:rawptr,name:string) -> (i64,kai.Error) {
        return s3_request((^S3_Client)(data),"HEAD",key(data,name))
    }
    remove :: proc(data:rawptr,name:string) -> kai.Error {
        _,e:=s3_request((^S3_Client)(data),"DELETE",key(data,name))
        return e==.Missing?.None:e
    }
    list :: proc(data:rawptr,folder:string,allocator:=context.temp_allocator) -> ([]Blob,kai.Error) {
        if !strings.has_suffix(folder,"/") || !s3_valid_key(folder[:len(folder)-1]) {return nil,.Invalid_Argument}
        c:=(^S3_Client)(data)
        items,e:=s3_list(c,fmt.tprintf("%s/%s",c.cfg.prefix,folder))
        if e!=.None {return nil,e}
        out,me:=make([]Blob,len(items),allocator)
        if me!=nil {return nil,.Out_Of_Memory}
        for x,i in items {
            name,ne:=strings.clone(x.key[len(c.cfg.prefix)+1:],allocator)
            if ne!=nil {return nil,.Out_Of_Memory}
            out[i]={name,x.size,x.modified}
        }
        return out,.None
    }
    presign_read :: proc(data:rawptr,name:string,seconds:i64,filename:="",allocator:=context.temp_allocator) -> (string,kai.Error) {
        return s3_presign((^S3_Client)(data),"GET",key(data,name),seconds,filename,allocator)
    }
    presign_write :: proc(data:rawptr,name:string,seconds:i64,allocator:=context.temp_allocator) -> (string,kai.Error) {
        return s3_presign((^S3_Client)(data),"PUT",key(data,name),seconds,"",allocator)
    }
    return {data=c,put=put,get_range=get_range,head=head,delete=remove,list=list,
            presign_read=presign_read,presign_write=presign_write}
}

object_stat :: proc(path:string) -> (size:i64,error:kai.Error) {
    info,e:=os.lstat(path,context.temp_allocator)
    if e==nil {
        if info.type!=.Regular {return 0,.Io}
        return info.size,.None
    }
    if code,ok:=e.(os.General_Error);ok && code==.Not_Exist {return 0,.Missing}
    return 0,.Io
}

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

blobs_open :: proc(sv:^Server,cfg:S3_Config) -> bool {
    if cfg=={} {
        sv.disk={sv.root}
        sv.blobs=disk_blobs(&sv.disk)
        return true
    }
    if !s3_init(&sv.s3,cfg) {return false}
    sv.blobs=s3_blobs(&sv.s3)
    return true
}
