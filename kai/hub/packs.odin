package hub

import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "mirai:kai"
import "mirai:std/blake3"
import "mirai:store"

// A pack is an object of the server's bucket: frames of chunks one after the
// other and nothing else, named by the BLAKE3 of all of it. What each holds is
// written on the server's disk (Pool), so a pack alone tells nothing.

PACK_TARGET :: 48<<20 // bytes a pack is closed at
PACK_LEAST :: 8<<20   // fewer wait on the disk for more to go with

// A chunk of a pack, as the disk keeps it too.
Pack_Entry :: struct #packed {
    hash:store.Hash,
    offset,stored,raw:u32le, // of its frame in the pack, and its bytes decoded
    codec:u8,
}
Pack_Location :: struct {pack:store.Hash,using entry:Pack_Entry}

@(private)
pack_key :: proc(c:^S3_Client,digest:store.Hash) -> string {
    return fmt.tprintf("%s/content/%s.pack",c.cfg.prefix,id_text(digest))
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

// Frames on their way to one pack, and the packs that go once it is there.
@(private)
Pack_Batch :: struct {
    bytes:[dynamic]u8,
    entries:[dynamic]Pack_Entry,
    replaced:[dynamic]store.Hash,
}

@(private)
pack_batch_destroy :: proc(b:^Pack_Batch) {
    delete(b.bytes)
    delete(b.entries)
    delete(b.replaced)
}

@(private)
pack_batch_add :: proc(p:^Pool,b:^Pack_Batch,hash:store.Hash,codec:u8,stored:[]u8,raw:int) -> kai.Error {
    if len(b.bytes)+len(stored)>PACK_TARGET {pack_batch_seal(p,b) or_return}
    if cap(b.bytes)==0 && reserve(&b.bytes,PACK_TARGET)!=nil {return .Out_Of_Memory}
    if _,e:=append(&b.entries,Pack_Entry{hash,u32le(len(b.bytes)),u32le(len(stored)),u32le(raw),codec});e!=nil {return .Out_Of_Memory}
    append(&b.bytes,..stored)
    return .None
}

// Writes the pack, then what it holds on the disk, and only then lets go of those it replaces.
@(private)
pack_batch_seal :: proc(p:^Pool,b:^Pack_Batch) -> kai.Error {
    if len(b.entries)>0 {
        digest:=store.Hash(blake3.hash(b.bytes[:]))
        pack_upload(p.bucket,pack_key(p.bucket,digest),b.bytes[:]) or_return
        pool_packs_add(p,digest,i64(len(b.bytes)),b.entries[:]) or_return
        p.sealed+=1
    }
    for pack in b.replaced {
        pool_pack_forget(p,pack) or_return
        _=s3_request(p.bucket,"DELETE",pack_key(p.bucket,pack)) or_return
        p.compacted+=1
    }
    clear(&b.bytes)
    clear(&b.entries)
    clear(&b.replaced)
    return .None
}

PACK_READ_SLACK :: 1<<20 // dead bytes read through between live frames rather than asking again
PACK_READ_MOST :: 16<<20

// Adds the frames of entries, sorted by their place in pack, to b, each decoded
// and checked: a damaged one goes no further.
@(private)
pack_live_add :: proc(p:^Pool,b:^Pack_Batch,pack:store.Hash,entries:[]Pack_Entry) -> kai.Error {
    spans:=make([][2]i64,len(entries),context.temp_allocator)
    for x,i in entries {spans[i]={i64(x.offset),i64(x.stored)}}
    reads:=make([dynamic]kai.Span_Read,context.temp_allocator)
    kai.reads_merge(spans,PACK_READ_SLACK,PACK_READ_MOST,&reads) or_return
    buffer:[dynamic]u8
    defer delete(buffer)
    raw:=kai.scratch_make()
    for r in reads {
        if resize(&buffer,int(r.size))!=nil {return .Out_Of_Memory}
        _=s3_request(p.bucket,"GET",pack_key(p.bucket,pack),r.offset,buffer[:]) or_return
        for x in entries[r.first:][:r.count] {
            stored:=buffer[i64(x.offset)-r.offset:][:x.stored]
            if store.chunk_decode(&p.s,x.codec,stored,raw[:x.raw])!=.None || store.address_of_bytes(raw[:x.raw])!=x.hash {return .Corrupt}
            pack_batch_add(p,b,x.hash,x.codec,stored,int(x.raw)) or_return
        }
    }
    return .None
}

// Where the bucket has the chunks of addresses that k holds and may names, as the
// answer to Packed: reads of whole runs of chunks asked for, each with a URL that
// opens those bytes alone, for what lies beside them may be another's. A run too
// short to be worth a read of its own is not said, and comes by Get.
@(private)
packed_answer :: proc(se:^Caller,id:u32,k:^Kept,may:^map[store.Hash]struct{},addresses:[]store.Hash) -> bool {
    p:=&se.sv.pool
    Part :: struct {index:int,at:Pack_Location}
    parts:=make([dynamic]Part,0,len(addresses),context.temp_allocator)
    sync.rw_mutex_shared_lock(&p.lock)
    for a,i in addresses {
        x,held:=p.packs[a]
        if !held || may!=nil && a not_in may^ || !store.chunk_here(&k.s,a) {continue}
        append(&parts,Part{i,x})
    }
    sync.rw_mutex_shared_unlock(&p.lock)
    slice.sort_by(parts[:],proc(a,b:Part) -> bool {
        a,b:=a,b
        return a.at.pack!=b.at.pack?string(a.at.pack[:])<string(b.at.pack[:]):a.at.offset<b.at.offset
    })
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u16le(0))
    reads:=0
    for first:=0;first<len(parts) && len(w.data)<kai.PACKED_ANSWER; {
        from:=&parts[first].at
        end,to:=first+1,int(from.offset+from.stored)
        for ;end<len(parts);end+=1 {
            x:=&parts[end].at
            if x.pack!=from.pack || int(x.offset)!=to || to+int(x.stored)-int(from.offset)>kai.PACKED_READ {break}
            to+=int(x.stored)
        }
        size:=to-int(from.offset)
        if size>=kai.PACKED_LEAST {
            url,e:=s3_presign(p.bucket,pack_key(p.bucket,from.pack),i64(from.offset),i64(size))
            if e==.None {
                kai.write_sized(&w,url)
                kai.write_value(&w,from.offset)
                kai.write_value(&w,u32le(size))
                kai.write_value(&w,u16le(end-first))
                for x in parts[first:end] {
                    kai.write_value(&w,kai.Packed_Part{u16le(x.index),x.at.offset-from.offset,x.at.stored,x.at.raw,x.at.codec})
                }
                reads+=1
            }
        }
        first=end
    }
    if w.failed {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
    count:=transmute([2]u8)u16le(reads)
    copy(w.data[:],count[:])
    return answer(se,id,w.data[:])
}
