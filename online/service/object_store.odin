package service

import "core:os"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:std/blake3"
import "mirai:store"

// A digest alone is not a grant: an account has the packages its own devices sent.
Object_Key :: struct {owner:kai.Principal_Id,digest:store.Hash}

@(private)
staging_dir :: proc(sv:^Service) -> string {
    return strings.concatenate({sv.root,"/releases/uploads"},context.temp_allocator)
}

@(private)
staging_path :: proc(sv:^Service,key:Object_Key) -> string {
    return strings.concatenate({staging_dir(sv),"/",hub.id_text(key.owner),"-",
                                hub.id_text(key.digest)},context.temp_allocator)
}

// The sealed packages are blobs of the server, in a folder for each account.
@(private)
OBJECTS :: "releases/"

@(private)
object_name :: proc(key:Object_Key) -> string {
    return strings.concatenate({OBJECTS,hub.id_text(key.owner),"/",hub.id_text(key.digest)},
                               context.temp_allocator)
}

// The key in the name of a sealed package, or of a staged one.
@(private)
object_key :: proc(name:string,staged:=false) -> (key:Object_Key,ok:bool) {
    file:=staged?name:strings.trim_prefix(name,OBJECTS)
    ok=len(file)==97 && file[32]==(staged?'-':'/') && kai.hex_parse(file[:32],key.owner[:]) &&
       kai.hex_parse(file[33:],key.digest[:])
    return
}

// Seals the package at path, which it takes. Each frame of an archive is a
// piece, so a file two archives hold is alike in both however small it is.
@(private)
object_seal :: proc(sv:^Service,key:Object_Key,path:string) -> kai.Error {
    sizes,far:=archive_pieces(path)
    defer delete(sizes)
    return hub.blob_put(&sv.blobs,object_name(key),path,{sizes[:],far})
}

@(private)
ARCHIVE_ENDS_MAX :: 32<<20 // of the tree and the table a sealing reads

// none for what is no archive, or one of more or larger frames than a packer
// makes. far: the frames.
@(private)
archive_pieces :: proc(path:string) -> (sizes:[dynamic]int,far:[2]int) {
    size,e:=hub.object_stat(path)
    head:[size_of(online.Release_Header)]u8
    if e!=.None || size<size_of(head) || hub.object_read(path,0,head[:])!=.None {return}
    tree,table,le:=online.release_layout(head[:],size)
    if le!=.None || tree+table>ARCHIVE_ENDS_MAX || table/size_of(online.Release_Frame)>1<<18 {return}
    ends,me:=make([]u8,int(tree+table))
    if me!=nil {return}
    defer delete(ends)
    if hub.object_read(path,0,ends[:tree])!=.None ||
       table>0 && hub.object_read(path,size-table,ends[tree:])!=.None {return}
    parts,pe:=online.release_parts(ends[:tree],ends[tree:],size)
    defer delete(parts)
    if pe!=.None {return}
    for part in parts {if part.size<=0 || part.size>store.CHUNK_MAX {return}}
    add :: proc(sizes:^[dynamic]int,bytes:[]u8) {
        for at:=0;at<len(bytes); {
            n:=store.chunk_cut(bytes[at:])
            append(sizes,n)
            at+=n
        }
    }
    add(&sizes,ends[:tree])
    far[0]=len(sizes)
    for part in parts {append(&sizes,int(part.size))}
    far[1]=len(sizes)
    add(&sizes,ends[tree:])
    return
}

@(private)
object_head :: proc(sv:^Service,key:Object_Key) -> (size:i64,error:kai.Error) {
    return hub.blob_size(&sv.blobs,object_name(key))
}

@(private)
object_get :: proc(sv:^Service,key:Object_Key,offset:i64,out:[]u8) -> kai.Error {
    return hub.blob_read(&sv.blobs,object_name(key),offset,out)
}

// Whether a staged file, or a sealed package (staged ""), is the one its key says.
@(private)
object_verify :: proc(sv:^Service,key:Object_Key,size:i64,staged:="") -> kai.Error {
    actual:=staged!=""?hub.object_stat(staged) or_return:object_head(sv,key) or_return
    if size<=0 || actual!=size {return .Corrupt}
    buffer,e:=make([]u8,int(min(size,1<<20)),context.allocator)
    if e!=nil {return .Out_Of_Memory}
    defer delete(buffer)
    h:blake3.Hasher
    for offset:i64=0;offset<size; {
        bytes:=buffer[:min(i64(len(buffer)),size-offset)]
        if staged!="" {hub.object_read(staged,offset,bytes) or_return}
        else {object_get(sv,key,offset,bytes) or_return}
        blake3.update(&h,bytes)
        offset+=i64(len(bytes))
    }
    return store.Hash(blake3.final(&h))==key.digest?.None:.Corrupt
}

// A file the catalog shows of a sealed package; nil when it has none that is valid.
@(private)
object_catalog_file :: proc(sv:^Service,key:Object_Key,size:i64,path:string) -> []u8 {
    head:=make([]u8,int(min(size,1<<20)),context.temp_allocator)
    if object_get(sv,key,0,head)!=.None {return nil}
    file:=online.release_catalog_file(head,path)
    if file.size==0 || file.offset>size-i64(file.size) {return nil}
    bytes:=make([]u8,file.size,context.temp_allocator)
    if object_get(sv,key,file.offset,bytes)!=.None || !online.catalog_file_valid(path,bytes) {return nil}
    return bytes
}

// Scan only canonical staging names. The release lock protects quota and in-flight seals.
@(private)
staging_scan :: proc(sv:^Service,cutoff:i64=0) -> (bytes:i64,error:kai.Error) {
    files,e:=os.read_all_directory_by_path(staging_dir(sv),context.temp_allocator)
    if e!=nil {
        if code,ok:=e.(os.General_Error);ok && code==.Not_Exist {return}
        return 0,.Io
    }
    for x in files {
        key,ok:=object_key(x.name,true)
        if x.type!=.Regular || !ok || x.size<0 || x.size>max(i64)-bytes {return 0,.Io}
        if cutoff>0 && time.to_unix_seconds(x.modification_time)<=cutoff &&
           !sv.sealing[key] && os.remove(staging_path(sv,key))==nil {continue}
        bytes+=x.size
        usage:=sv.staged[key.owner]
        usage.bytes+=x.size
        usage.files+=1
        sv.staged[key.owner]=usage
    }
    return
}

