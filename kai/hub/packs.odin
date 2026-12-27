package hub

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:kai"
import "mirai:std/blake3"
import "mirai:store"

Pack_Kind :: enum u8 {Meta,Data,Ddc}
Pack_Chunk :: struct {hash:store.Hash,bytes:[]u8}
Pack_Entry :: struct {hash:store.Hash,offset:i64,size:int}
Pack_Location :: struct {pack:store.Hash,entry:Pack_Entry}
Pack_Index :: map[store.Hash]Pack_Location

PACK_TARGET :: 48<<20
PACK_MAX :: 64<<20
PACK_HEADER :: 8
PACK_ENTRY :: 44
// MPAK, version u16, kind u8, reserved u8, count u32, offset and size u64,
// trailer BLAKE3, then the BLAKE3 of all preceding bytes (the object name).
PACK_FOOTER :: 92

pack_prefix :: proc(c:^S3_Client,team:kai.Team_Id,repo:kai.Repo_Id,kind:Pack_Kind) -> string {
    if kind==.Ddc && team=={} {return ""}
    if kind==.Ddc {return fmt.tprintf("%s/ddc/%s/",c.cfg.prefix,id_text(team))}
    if repo=={} {return ""}
    return fmt.tprintf("%s/repos/%s/%s/",c.cfg.prefix,id_text(repo),
                       kind==.Meta?"meta":"data")
}

@(private)
pack_space :: proc(c:^S3_Client,prefix:string) -> (kind:Pack_Kind,error:kai.Error) {
    rest:=strings.trim_prefix(prefix,fmt.tprintf("%s/",c.cfg.prefix))
    space,_:=strings.split_iterator(&rest,"/")
    owner,_:=strings.split_iterator(&rest,"/")
    team:kai.Team_Id
    repo:kai.Repo_Id
    if space=="ddc" {
        if !kai.hex_parse(owner,team[:]) || team=={} {return {},.Invalid_Argument}
        kind=.Ddc
    } else {
        if space!="repos" || !kai.hex_parse(owner,repo[:]) || repo=={} {return {},.Invalid_Argument}
        kind=rest=="meta/"?.Meta:.Data
    }
    if prefix!=pack_prefix(c,team,repo,kind) {return {},.Invalid_Argument}
    return
}

pack_key :: proc(prefix:string,digest:store.Hash) -> string {
    return fmt.tprintf("%s%s.mpak",prefix,id_text(digest))
}

@(private)
pack_header :: proc(w:^kai.Writer,kind:Pack_Kind) {
    kai.write_string(w,"MPAK")
    kai.write_value(w,u16le(1))
    kai.write_value(w,kind)
    kai.write_value(w,u8(0))
}

@(private)
pack_upload :: proc(c:^S3_Client,key:string,data:[]u8) -> kai.Error {
    folder,e:=os.make_directory_temp("","mirai-pack-*",context.temp_allocator)
    if e!=nil {return .Io}
    defer os.remove_all(folder)
    path:=fmt.tprintf("%s/upload",folder)
    f,fe:=os.open(path,{.Write,.Create,.Excl},{.Read_User,.Write_User})
    if fe!=nil {return .Io}
    n,we:=os.write(f,data)
    os.close(f)
    if we!=nil || n!=len(data) {return .Io}
    _=s3_request(c,"PUT",key,file=path) or_return
    return .None
}

// Sorting the records too makes identical sets converge and lets a trailer
// reader prove that offsets partition the payload without fetching it.
pack_seal :: proc(c:^S3_Client,prefix:string,kind:Pack_Kind,chunks:[]Pack_Chunk,
                  allocator:=context.temp_allocator) ->
    (digest:store.Hash,entries:[]Pack_Entry,error:kai.Error) {
    space:=pack_space(c,prefix) or_return
    if kind!=space || len(chunks)==0 {return {},nil,.Invalid_Argument}
    size:=PACK_HEADER+PACK_FOOTER
    for chunk in chunks {
        if len(chunk.bytes)==0 {return {},nil,.Invalid_Argument}
        if len(chunk.bytes)>PACK_MAX-size-36-PACK_ENTRY {return {},nil,.Too_Large}
        size+=36+len(chunk.bytes)+PACK_ENTRY
        if store.Hash(blake3.hash(chunk.bytes))!=chunk.hash {return {},nil,.Corrupt}
    }
    sorted,e:=slice.clone(chunks,context.allocator)
    if e!=nil {return {},nil,.Out_Of_Memory}
    defer delete(sorted)
    slice.sort_by(sorted,proc(a,b:Pack_Chunk)->bool {
        x,y:=a.hash,b.hash
        return mem.compare(x[:],y[:])<0
    })
    buf,be:=make([dynamic]u8,0,size,context.allocator)
    if be!=nil {return {},nil,.Out_Of_Memory}
    defer delete(buf)
    w:=kai.Writer{data=buf}
    pack_header(&w,kind)
    index,ie:=make([]Pack_Entry,len(sorted),allocator)
    if ie!=nil {return {},nil,.Out_Of_Memory}
    defer if error!=.None {delete(index,allocator)}
    for chunk,i in sorted {
        if i>0 && chunk.hash==sorted[i-1].hash {return {},nil,.Invalid_Argument}
        kai.write_value(&w,chunk.hash)
        kai.write_value(&w,u32le(len(chunk.bytes)))
        index[i]={chunk.hash,i64(len(w.data)),len(chunk.bytes)}
        kai.write_bytes(&w,chunk.bytes)
    }
    start:=len(w.data)
    for entry in index {
        kai.write_value(&w,entry.hash)
        kai.write_value(&w,u64le(entry.offset))
        kai.write_value(&w,u32le(entry.size))
    }
    trailer:=blake3.hash(w.data[start:])
    pack_header(&w,kind)
    kai.write_value(&w,u32le(len(index)))
    kai.write_value(&w,u64le(start))
    kai.write_value(&w,u64le(len(index)*PACK_ENTRY))
    kai.write_value(&w,trailer)
    digest=store.Hash(blake3.hash(w.data[:]))
    kai.write_value(&w,digest)
    if w.failed || len(w.data)!=size {return {},nil,.Out_Of_Memory}
    pack_upload(c,pack_key(prefix,digest),w.data[:]) or_return
    return digest,index,.None
}

// A short final pack is sealed before the caller acknowledges a durable write.
pack_write :: proc(c:^S3_Client,prefix:string,kind:Pack_Kind,chunks:[]Pack_Chunk,
                   target:=PACK_TARGET) -> kai.Error {
    if target<=PACK_HEADER+PACK_FOOTER || target>PACK_MAX {return .Invalid_Argument}
    for first:=0;first<len(chunks); {
        end:=first
        size:=PACK_HEADER+PACK_FOOTER
        for end<len(chunks) {
            n:=len(chunks[end].bytes)
            if n>PACK_MAX {return .Too_Large}
            size+=36+n+PACK_ENTRY
            if size>target && end>first {break}
            end+=1
        }
        _,entries:=pack_seal(c,prefix,kind,chunks[first:end],context.allocator) or_return
        delete(entries)
        first=end
    }
    return .None
}

pack_read_chunk :: proc(c:^S3_Client,key:string,entry:Pack_Entry,out:[]u8) -> kai.Error {
    if entry.size<=0 || entry.size!=len(out) || entry.offset<PACK_HEADER+36 ||
       entry.offset>PACK_MAX-i64(entry.size)-PACK_FOOTER {return .Invalid_Argument}
    _=s3_request(c,"GET",key,entry.offset,out) or_return
    return store.Hash(blake3.hash(out))==entry.hash?.None:.Corrupt
}

@(private)
pack_trailer :: proc(c:^S3_Client,prefix:string,kind:Pack_Kind,item:S3_Item) ->
    (digest:store.Hash,entries:[]Pack_Entry,error:kai.Error) {
    name:=strings.trim_suffix(strings.trim_prefix(item.key,prefix),".mpak")
    if !kai.hex_parse(name,digest[:]) || pack_key(prefix,digest)!=item.key ||
       item.size<PACK_HEADER+PACK_FOOTER || item.size>PACK_MAX {return {},nil,.Corrupt}
    footer:[PACK_FOOTER]u8
    _=s3_request(c,"GET",item.key,item.size-PACK_FOOTER,footer[:]) or_return
    r:=kai.Reader{data=footer[:]}
    if string(kai.read_bytes(&r,4))!="MPAK" {return {},nil,.Corrupt}
    if kai.read_value(&r,u16le)!=1 {return {},nil,.Version}
    if kai.read_value(&r,u8)!=u8(kind) || kai.read_value(&r,u8)!=0 {return {},nil,.Corrupt}
    count:=int(kai.read_value(&r,u32le))
    start:=i64(kai.read_value(&r,u64le))
    size:=int(kai.read_value(&r,u64le))
    checksum:=kai.read_value(&r,blake3.Hash)
    if kai.read_value(&r,store.Hash)!=digest || r.short || count==0 ||
       size!=count*PACK_ENTRY || start<PACK_HEADER || start!=item.size-PACK_FOOTER-i64(size) {
        return {},nil,.Corrupt
    }
    trailer,e:=make([]u8,size,context.allocator)
    if e!=nil {return {},nil,.Out_Of_Memory}
    defer delete(trailer)
    _=s3_request(c,"GET",item.key,start,trailer) or_return
    if blake3.hash(trailer)!=checksum {return {},nil,.Corrupt}
    index,ie:=make([]Pack_Entry,count,context.allocator)
    if ie!=nil {return {},nil,.Out_Of_Memory}
    defer if error!=.None {delete(index)}
    r={data=trailer}
    at:i64=PACK_HEADER
    for &entry,i in index {
        entry.hash=kai.read_value(&r,store.Hash)
        entry.offset=i64(kai.read_value(&r,u64le))
        entry.size=int(kai.read_value(&r,u32le))
        if entry.offset!=at+36 || entry.size==0 ||
           i>0 && mem.compare(index[i-1].hash[:],entry.hash[:])>=0 {return {},nil,.Corrupt}
        at=entry.offset+i64(entry.size)
    }
    if at!=start || r.short {return {},nil,.Corrupt}
    return digest,index,.None
}

pack_rebuild_index :: proc(c:^S3_Client,prefix:string,allocator:=context.allocator) ->
    (index:Pack_Index,error:kai.Error) {
    kind:=pack_space(c,prefix) or_return
    items:=s3_list(c,prefix,".mpak") or_return
    rebuilt:=make(Pack_Index,allocator)
    defer if error!=.None {delete(rebuilt)}
    for item in items {
        digest,entries:=pack_trailer(c,prefix,kind,item) or_return
        defer delete(entries)
        for entry in entries {
            if _,me:=map_insert(&rebuilt,entry.hash,Pack_Location{digest,entry});me!=nil {
                return nil,.Out_Of_Memory
            }
        }
    }
    return rebuilt,.None
}

// Dead bytes read through between live chunks rather than paying another request.
PACK_READ_SLACK :: 1<<20
PACK_READ_MOST :: 16<<20

// The live chunks of a pack in few ranged reads, each chunk checked against its hash.
@(private)
pack_read_live :: proc(c:^S3_Client,key:string,entries:[]Pack_Entry,live_set:map[store.Hash]bool,
                       live,count:int) -> (data:[]u8,chunks:[]Pack_Chunk,error:kai.Error) {
    spans:=make([dynamic][2]i64,0,count,context.temp_allocator)
    reads:=make([dynamic]kai.Span_Read,context.temp_allocator)
    data_e,chunks_e:mem.Allocator_Error
    data,data_e=make([]u8,live,context.allocator)
    chunks,chunks_e=make([]Pack_Chunk,count,context.allocator)
    defer if error!=.None {delete(data);delete(chunks)}
    if data_e!=nil || chunks_e!=nil {return data,chunks,.Out_Of_Memory}
    for entry in entries {
        if !live_set[entry.hash] {continue}
        if _,e:=append(&spans,[2]i64{entry.offset,i64(entry.size)});e!=nil {return data,chunks,.Out_Of_Memory}
        chunks[len(spans)-1].hash=entry.hash
    }
    kai.reads_merge(spans[:],PACK_READ_SLACK,PACK_READ_MOST,&reads) or_return
    buffer:[dynamic]u8
    defer delete(buffer)
    at:=0
    for r in reads {
        if r.offset<PACK_HEADER+36 || r.offset>PACK_MAX-r.size-PACK_FOOTER {return data,chunks,.Corrupt}
        if resize(&buffer,int(r.size))!=nil {return data,chunks,.Out_Of_Memory}
        _=s3_request(c,"GET",key,r.offset,buffer[:]) or_return
        for span,i in spans[r.first:][:r.count] {
            out:=data[at:][:span[1]]
            copy(out,buffer[span[0]-r.offset:][:span[1]])
            chunk:=&chunks[r.first+i]
            if store.Hash(blake3.hash(out))!=chunk.hash {return data,chunks,.Corrupt}
            chunk.bytes=out
            at+=len(out)
        }
    }
    return data,chunks,.None
}

// The caller holds the space's writer lock and supplies its complete live set.
// The cutoff is an inclusive Unix second. Replace before removing any source.
// purge: whatever is not live leaves the bucket now, for it was removed for good,
// and not only from old packs that are mostly dead. compacted counts the packs
// that went.
pack_sweep :: proc(c:^S3_Client,prefix:string,live_set:map[store.Hash]bool,
                   grace_cutoff:i64,purge:=false,compacted:^int=nil) -> kai.Error {
    kind:=pack_space(c,prefix) or_return
    items:=s3_list(c,prefix,".mpak") or_return
    for item in items {
        if item.modified>grace_cutoff && !purge {continue}
        _,entries:=pack_trailer(c,prefix,kind,item) or_return
        defer delete(entries)
        live,total,count:=0,0,0
        for entry in entries {
            total+=entry.size
            if live_set[entry.hash] {live+=entry.size;count+=1}
        }
        if purge?live==total:live*2>=total {continue}
        if live>0 {
            data,chunks:=pack_read_live(c,item.key,entries,live_set,live,count) or_return
            defer {delete(data);delete(chunks)}
            _,sealed:=pack_seal(c,prefix,kind,chunks,context.allocator) or_return
            delete(sealed)
        }
        _=s3_request(c,"DELETE",item.key) or_return
        if compacted!=nil {compacted^+=1}
    }
    return .None
}
