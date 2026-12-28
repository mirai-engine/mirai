package hub

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:store"

// The files an extension seals, by a name of folders. What is alike in several,
// as the assets of a game in its packages for each system, in its earlier
// releases and in other games, is kept once: a blob is an object of a store on
// the disk, and its name a ref, whose namespace is the folder with '.' for '/'.
// With a bucket the chunks of the far pieces of a file go there, in packs, and
// the disk keeps what names them.

Blobs :: struct {
    root:string,
    bucket:^S3_Client, // nil: the disk keeps every chunk
    of:^Server,
    lock:sync.Mutex,   // of the opening
    open:bool,
    s:store.Store,
    gate:sync.RW_Mutex, // held shared by who reads or puts, and exclusive by a sweep
    packs:Pack_Index,   // where the bucket has each chunk; under packs_lock
    packs_lock:sync.RW_Mutex,
}

Blob :: struct {
    name:string,
    size:i64,
    modified:i64, // Unix seconds
}

// The sizes of the parts of a file in order, each up to store.CHUNK_MAX, and
// which go to a bucket: the others are read often by the server itself. The same
// bytes are always given the same.
Blob_Pieces :: struct {
    sizes:[]int,
    far:[2]int, // from, to
}

BLOB_PACKS :: "packs" // the namespace of what each pack of the bucket holds

// The store and the ref of name. Missing while nothing was put.
@(private)
blob_find :: proc(d:^Blobs,name:string,make:=false) -> (s:^store.Store,space,file:string,error:kai.Error) {
    slash:=strings.last_index_byte(name,'/')
    if !s3_valid_key(name) || slash<0 || strings.contains_rune(name,'.') || name[:slash]==BLOB_PACKS {error=.Invalid_Argument;return}
    space,_=strings.replace_all(name[:slash],"/",".",context.temp_allocator)
    file=name[slash+1:]
    s,error=blobs_store(d,make)
    return
}

@(private)
blob_object :: proc(d:^Blobs,name:string) -> (o:store.Object,error:kai.Error) {
    s,space,file:=blob_find(d,name) or_return
    address,e:=store.ref_get(s,space,file)
    if e==.None {
        o,e=store.object_open(s,address)
        if e==.Missing {e=.Corrupt}
    }
    return o,kai.store_error(e)
}

// Keeps the file at staged as name and takes it away. A name that holds the
// same bytes already is a success, and one that holds others is Corrupt.
blob_put :: proc(d:^Blobs,name,staged:string,pieces:=Blob_Pieces{}) -> kai.Error {
    s,space,file:=blob_find(d,name,true) or_return
    sync.rw_mutex_shared_lock(&d.gate)
    defer sync.rw_mutex_shared_unlock(&d.gate)
    address:=blob_write(d,s,staged,pieces) or_return
    held,e:=store.ref_get(s,space,file)
    if e==.None && held!=address {return .Corrupt}
    if e==.Missing {e=store.ref_set(s,space,file,address)}
    if e!=.None {return kai.store_error(e)}
    return os.remove(staged)==nil?.None:.Io
}

@(private)
blob_write :: proc(d:^Blobs,s:^store.Store,path:string,pieces:Blob_Pieces) -> (address:store.Hash,error:kai.Error) {
    f,fe:=os.open(path)
    if fe!=nil {return {},.Io}
    defer os.close(f)
    buffer,me:=make([]u8,1<<20)
    if me!=nil {return {},.Out_Of_Memory}
    defer delete(buffer)
    p,e:=store.put_begin(s)
    if e!=.None {return {},kai.store_error(e)}
    defer store.put_abandon(&p) // nothing after put_finish
    if len(pieces.sizes)==0 {
        for {
            n,re:=os.read(f,buffer)
            if n>0 {if we:=store.put_write(&p,buffer[:n]);we!=.None {return {},kai.store_error(we)}}
            if re!=nil && re!=.EOF {return {},.Io}
            if n<=0 || re==.EOF {break}
        }
    } else {
        batch:Blob_Batch
        defer blob_batch_destroy(&batch)
        at:i64
        for size,i in pieces.sizes {
            if size<=0 || size>store.CHUNK_MAX {return {},.Invalid_Argument}
            bytes:=buffer[:size]
            if n,_:=os.read_at(f,bytes,at);n!=size {return {},.Invalid_Argument}
            at+=i64(size)
            if d.bucket==nil || i<pieces.far[0] || i>=pieces.far[1] {
                if we:=store.put_piece(&p,bytes);we!=.None {return {},kai.store_error(we)}
                continue
            }
            chunk:=store.address_of_bytes(bytes)
            if _,held:=blob_packed(d,chunk);!held {blob_batch_add(d,s,&batch,chunk,bytes) or_return}
            if we:=store.put_piece_elsewhere(&p,chunk,size);we!=.None {return {},kai.store_error(we)}
        }
        if end,se:=os.file_size(f);se!=nil || end!=at {return {},.Invalid_Argument}
        blob_batch_seal(d,s,&batch) or_return
    }
    address,_,e=store.put_finish(&p)
    return address,kai.store_error(e)
}

// Chunks on their way to one pack.
@(private)
Blob_Batch :: struct {
    bytes:[dynamic]u8, // with room for a whole pack from the first, so chunks stay where they are
    chunks:[dynamic]Pack_Chunk,
    seen:map[store.Hash]struct{},
    size:int,
}

@(private)
blob_batch_destroy :: proc(b:^Blob_Batch) {
    delete(b.bytes)
    delete(b.chunks)
    delete(b.seen)
}

@(private)
blob_batch_add :: proc(d:^Blobs,s:^store.Store,b:^Blob_Batch,address:store.Hash,bytes:[]u8) -> kai.Error {
    if address in b.seen {return .None}
    if b.size+len(bytes)+36+PACK_ENTRY>PACK_TARGET-PACK_HEADER-PACK_FOOTER {blob_batch_seal(d,s,b) or_return}
    if cap(b.bytes)==0 && reserve(&b.bytes,PACK_TARGET)!=nil {return .Out_Of_Memory}
    from:=len(b.bytes)
    append(&b.bytes,..bytes)
    if _,e:=append(&b.chunks,Pack_Chunk{address,b.bytes[from:]});e!=nil {return .Out_Of_Memory}
    b.seen[address]={}
    b.size+=len(bytes)+36+PACK_ENTRY
    return .None
}

@(private)
blob_batch_seal :: proc(d:^Blobs,s:^store.Store,b:^Blob_Batch) -> kai.Error {
    if len(b.chunks)==0 {return .None}
    blob_pack_write(d,s,b.chunks[:]) or_return
    clear(&b.bytes)
    clear(&b.chunks)
    clear(&b.seen)
    b.size=0
    return .None
}

// A pack in the bucket, and then what it holds on the disk.
@(private)
blob_pack_write :: proc(d:^Blobs,s:^store.Store,chunks:[]Pack_Chunk) -> kai.Error {
    digest,entries:=pack_seal(d.bucket,pack_prefix(d.bucket,{},.Release),.Release,chunks,context.allocator) or_return
    defer delete(entries)
    address,e:=store.put(s,slice.to_bytes(entries))
    if e==.None {e=store.ref_set(s,BLOB_PACKS,id_text(digest),address)}
    if e!=.None {return kai.store_error(e)}
    return blob_packs_add(d,digest,entries)
}

@(private)
blob_packs_add :: proc(d:^Blobs,digest:store.Hash,entries:[]Pack_Entry) -> kai.Error {
    sync.rw_mutex_lock(&d.packs_lock)
    defer sync.rw_mutex_unlock(&d.packs_lock)
    for x in entries {
        if _,e:=map_insert(&d.packs,x.hash,Pack_Location{digest,x});e!=nil {return .Out_Of_Memory}
    }
    return .None
}

@(private)
blob_packed :: proc(d:^Blobs,address:store.Hash) -> (at:Pack_Location,found:bool) {
    sync.rw_mutex_shared_lock(&d.packs_lock)
    defer sync.rw_mutex_shared_unlock(&d.packs_lock)
    at,found=d.packs[address]
    return
}

// Fills out with the bytes from offset on: all of them or an error.
blob_read :: proc(d:^Blobs,name:string,offset:i64,out:[]u8) -> kai.Error {
    if offset<0 || len(out)==0 || offset>max(i64)-i64(len(out)) {return .Invalid_Argument}
    sync.rw_mutex_shared_lock(&d.gate)
    defer sync.rw_mutex_shared_unlock(&d.gate)
    o:=blob_object(d,name) or_return
    defer store.object_close(&o)
    if u64(offset)+u64(len(out))>store.object_size(&o) {return .Io}
    e:=store.object_read(&o,u64(offset),out)
    if e!=.Missing || d.bucket==nil {return kai.store_error(e)}
    // Chunks that follow each other in a pack are read at once.
    Part :: struct {leaf:store.Leaf,at:Pack_Location}
    buffer:[dynamic]u8
    defer delete(buffer)
    end:=u64(offset)+u64(len(out))
    for at:=u64(offset);at<end; {
        parts:=make([dynamic]Part,context.temp_allocator)
        for next:=at;next<end; {
            leaf,le:=store.object_leaf(&o,next)
            if le!=.None {return kai.store_error(le)}
            x,held:=blob_packed(d,leaf.address)
            if held && x.entry.size!=int(leaf.size) {return .Corrupt}
            if n:=len(parts);n>0 {
                last:=parts[n-1].at
                if !held || last.entry.size==0 || x.pack!=last.pack || x.entry.offset!=last.entry.offset+i64(last.entry.size)+36 {break}
            }
            append(&parts,Part{leaf,x})
            next=leaf.offset+leaf.size
            if !held {break}
        }
        first:=parts[0].at
        size:=int(parts[0].leaf.size)
        if n:=len(parts);n>1 {size=int(parts[n-1].at.entry.offset-first.entry.offset)+parts[n-1].at.entry.size}
        if resize(&buffer,max(size,store.CHUNK_MAX))!=nil {return .Out_Of_Memory}
        bytes:=buffer[:size]
        if first.entry.size==0 { // on the disk alone
            read,re:=store.chunk_read(&d.s,parts[0].leaf.address,buffer[:])
            if re!=.None {return kai.store_error(re)}
            bytes=read
        } else {
            _=s3_request(d.bucket,"GET",pack_key(pack_prefix(d.bucket,{},.Release),first.pack),first.entry.offset,bytes) or_return
        }
        for x in parts {
            from:=first.entry.size==0?0:int(x.at.entry.offset-first.entry.offset)
            chunk:=bytes[from:][:x.leaf.size]
            if store.address_of_bytes(chunk)!=x.leaf.address {return .Corrupt}
            skip:=at-x.leaf.offset
            at+=u64(copy(out[at-u64(offset):],chunk[skip:]))
        }
    }
    return .None
}

// Its size; Missing apart from a storage that fails.
blob_size :: proc(d:^Blobs,name:string) -> (size:i64,error:kai.Error) {
    o:=blob_object(d,name) or_return
    defer store.object_close(&o)
    return i64(store.object_size(&o)),.None
}

// Leaves no such name: one that is not there is a success. The next sweep frees its chunks.
blob_delete :: proc(d:^Blobs,name:string) -> kai.Error {
    s,space,file,e:=blob_find(d,name)
    if e==.None {e=kai.store_error(store.ref_remove(s,space,file))}
    return e==.Missing?.None:e
}

// What is in a folder of names (it ends in '/') and in those under it, in no
// order, in the temp allocator; none when there is no such folder.
blob_list :: proc(d:^Blobs,folder:string) -> (blobs:[]Blob,error:kai.Error) {
    if !strings.has_suffix(folder,"/") {return nil,.Invalid_Argument}
    s,space,_,fe:=blob_find(d,strings.concatenate({folder,"x"},context.temp_allocator))
    if fe!=.None {return nil,fe==.Missing?.None:fe}
    sync.rw_mutex_shared_lock(&d.gate)
    defer sync.rw_mutex_shared_unlock(&d.gate)
    out:=make([dynamic]Blob,context.temp_allocator)
    spaces,e:=store.ref_namespaces(s,context.temp_allocator)
    if e!=.None {return nil,kai.store_error(e)}
    inside:=strings.concatenate({space,"."},context.temp_allocator)
    for x in spaces {
        if x!=space && !strings.has_prefix(x,inside) {continue}
        refs,re:=store.ref_list(s,x,context.temp_allocator)
        if re!=.None {return nil,kai.store_error(re)}
        path,_:=strings.replace_all(x,".","/",context.temp_allocator)
        for ref in refs {
            o,oe:=store.object_open(s,ref.hash)
            if oe!=.None {return nil,.Corrupt}
            size:=i64(store.object_size(&o))
            store.object_close(&o)
            name:=strings.concatenate({path,"/",ref.name},context.temp_allocator)
            if _,ae:=append(&out,Blob{name,size,ref.time/1_000_000_000});ae!=nil {return nil,.Out_Of_Memory}
        }
    }
    return out[:],.None
}

// The bytes all of it takes, on the disk and in the bucket.
blobs_used :: proc(d:^Blobs) -> (bytes:i64,error:kai.Error) {
    s,e:=blobs_store(d,false)
    if e!=.None {return 0,e==.Missing?.None:e}
    held,ue:=store.usage(s)
    bytes=held.bytes+held.lent
    sync.rw_mutex_shared_lock(&d.packs_lock)
    defer sync.rw_mutex_shared_unlock(&d.packs_lock)
    for _,x in d.packs {bytes+=i64(x.entry.size)}
    return bytes,kai.store_error(ue)
}

// The bytes name takes beyond the chunks in seen, and adds its own to them.
blob_weigh :: proc(d:^Blobs,name:string,seen:^map[store.Hash]struct{}) -> (bytes:i64,error:kai.Error) {
    s,space,file:=blob_find(d,name) or_return
    address,e:=store.ref_get(s,space,file)
    if e!=.None {return 0,kai.store_error(e)}
    scratch,me:=make([]u8,store.CHUNK_MAX)
    if me!=nil {return 0,.Out_Of_Memory}
    defer delete(scratch)
    chunks:[dynamic]store.Hash
    defer delete(chunks)
    kai.object_chunks(s,address,scratch,seen,&chunks) or_return
    for chunk in chunks {
        n,here:=store.chunk_stored(s,chunk)
        if !here {
            at,_:=blob_packed(d,chunk)
            n=at.entry.size
        }
        bytes+=i64(n)
    }
    return
}

@(private) LOCATED_ANSWER :: 256<<10 // bytes of an answer past which it says no more
@(private) LOCATED_PARTS :: 4096     // of one read

// Where the bucket has spans of name ({offset, size}, ascending), as an answer to
// Release_Locate (online.Msg): reads of the bucket, each a URL that opens those
// bytes alone, and the parts of the file each holds. What it does not say is read
// from the server.
blob_locate :: proc(d:^Blobs,name:string,spans:[][2]i64) -> (answer:[]u8,error:kai.Error) {
    Run :: struct {pack:store.Hash,from,to:i64,parts:[dynamic]kai.Located_Part}
    reads:=0
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u16le(0))
    if d.bucket==nil {return w.data[:],.None}
    sync.rw_mutex_shared_lock(&d.gate)
    defer sync.rw_mutex_shared_unlock(&d.gate)
    o:=blob_object(d,name) or_return
    defer store.object_close(&o)
    run:=Run{parts=make([dynamic]kai.Located_Part,context.temp_allocator)}
    end :: proc(d:^Blobs,w:^kai.Writer,run:^Run,reads:^int) -> kai.Error {
        if len(run.parts)==0 {return .None}
        url:=s3_presign(d.bucket,pack_key(pack_prefix(d.bucket,{},.Release),run.pack),run.from,run.to-run.from) or_return
        kai.write_sized(w,url)
        kai.write_value(w,u64le(run.from))
        kai.write_value(w,u32le(run.to-run.from))
        kai.write_value(w,u16le(len(run.parts)))
        kai.write_bytes(w,slice.to_bytes(run.parts[:]))
        clear(&run.parts)
        reads^+=1
        return .None
    }
    for span in spans {
        if span[0]<0 || span[1]<=0 || span[0]>i64(store.object_size(&o))-span[1] {return nil,.Invalid_Argument}
        for at:=span[0];at<span[0]+span[1] && len(w.data)<LOCATED_ANSWER; {
            leaf,e:=store.object_leaf(&o,u64(at))
            if e!=.None {return nil,kai.store_error(e)}
            at=i64(leaf.offset+leaf.size)
            x,held:=blob_packed(d,leaf.address)
            if !held {continue}
            size:=i64(x.entry.size)
            // Records follow each other with their head between them.
            if len(run.parts)>0 && (x.pack!=run.pack || x.entry.offset!=run.to+36 ||
               x.entry.offset+size-run.from>kai.LOCATED_READ || len(run.parts)>=LOCATED_PARTS) {
                end(d,&w,&run,&reads) or_return
            }
            if len(run.parts)==0 {run.pack,run.from=x.pack,x.entry.offset}
            run.to=x.entry.offset+size
            append(&run.parts,kai.Located_Part{u64le(leaf.offset),u32le(x.entry.offset-run.from),u32le(size),leaf.address})
        }
    }
    end(d,&w,&run,&reads) or_return
    if w.failed || reads>int(max(u16)) {return nil,.Out_Of_Memory}
    count:=transmute([2]u8)u16le(reads)
    copy(w.data[:],count[:])
    return w.data[:],.None
}

blobs_open :: proc(sv:^Server,cfg:S3_Config) -> bool {
    if cfg!={} {
        if !s3_init(&sv.s3,cfg) {return false}
        sv.blobs.bucket=&sv.s3
    }
    sv.blobs.of=sv
    root,e:=strings.concatenate({sv.root,"/blobs"},sv.allocator)
    sv.blobs.root=root
    return e==nil
}

@(private)
blobs_close :: proc(sv:^Server) {
    d:=&sv.blobs
    if d.open {store.close(&d.s)}
    delete(d.packs)
    delete(d.root,sv.allocator)
    d^={}
}

// Opened as it is first asked for: a server that seals nothing has none.
@(private)
blobs_store :: proc(d:^Blobs,make:bool) -> (s:^store.Store,error:kai.Error) {
    sync.mutex_lock(&d.lock)
    defer sync.mutex_unlock(&d.lock)
    if d.open {return &d.s,.None}
    if !make && !os.is_dir(d.root) {return nil,.Missing}
    if os.make_directory_all(d.root)!=nil && !os.is_dir(d.root) {return nil,.Io}
    e:store.Error
    d.s,e=store.open(d.root,runtime.heap_allocator())
    if e!=.None {return nil,kai.store_error(e)}
    if d.of.pool.open {
        if e=pool_lend(d.of,&d.s);e!=.None {
            store.close(&d.s)
            return nil,kai.store_error(e)
        }
    }
    if pe:=blob_packs_read(d);pe!=.None {
        store.close(&d.s)
        return nil,pe
    }
    d.open=true
    return &d.s,.None
}

@(private)
blob_packs_read :: proc(d:^Blobs) -> kai.Error {
    d.packs=make(Pack_Index,runtime.heap_allocator())
    if d.bucket==nil {return .None}
    refs,e:=store.ref_list(&d.s,BLOB_PACKS,context.temp_allocator)
    if e!=.None {return kai.store_error(e)}
    for ref in refs {
        digest:store.Hash
        if !kai.hex_parse(ref.name,digest[:]) {return .Corrupt}
        o,oe:=store.object_open(&d.s,ref.hash)
        if oe!=.None {return kai.store_error(oe)}
        defer store.object_close(&o)
        size:=int(store.object_size(&o))
        if size%size_of(Pack_Entry)!=0 {return .Corrupt}
        entries,me:=make([]Pack_Entry,size/size_of(Pack_Entry))
        if me!=nil {return .Out_Of_Memory}
        defer delete(entries)
        if re:=store.object_read(&o,0,slice.to_bytes(entries));re!=.None {return kai.store_error(re)}
        blob_packs_add(d,digest,entries) or_return
    }
    return .None
}

// Frees the chunks no blob names, of the disk and of the bucket. A pack under
// half live is written again without them.
@(private)
blobs_sweep :: proc(sv:^Server,now:time.Time,swept:^Swept,reclaim:=false) {
    d:=&sv.blobs
    s,e:=blobs_store(d,false)
    if e!=.None {return}
    sync.rw_mutex_lock(&d.gate)
    defer sync.rw_mutex_unlock(&d.gate)
    options:=store.Sweep_Options{now=now,reclaim=reclaim || sv.options.sweep_reclaim,wait=true,whole=d.bucket==nil,reserve=reserve_of(sv,s)}
    if d.bucket==nil {
        sweep_store(s,nil,options,swept)
        return
    }
    if pe:=blob_packs_sweep(d,s);pe!=.None {swept_left(swept,.Unreadable)}
    // Chunks that are in the bucket are not here, which is nothing lost.
    result,se:=store.sweep(s,nil,options)
    if se!=.None || result.busy {swept_left(swept,se!=.None?.Unreadable:.Busy);return}
    swept.bytes+=result.bytes_freed
    swept.live+=result.bytes_live
    swept.compacted+=result.packs_compacted
    swept.stores+=1
}

// Frees now all that nothing names, however fresh.
blobs_reclaim :: proc(sv:^Server) {
    swept:Swept
    blobs_sweep(sv,time.now(),&swept,true)
}

@(private)
blob_packs_sweep :: proc(d:^Blobs,s:^store.Store) -> kai.Error {
    c:=d.bucket
    prefix:=pack_prefix(c,{},.Release)
    scratch,me:=make([]u8,store.CHUNK_MAX)
    if me!=nil {return .Out_Of_Memory}
    defer delete(scratch)
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    named:=make([dynamic]store.Hash,context.temp_allocator)
    spaces,e:=store.ref_namespaces(s,context.temp_allocator)
    if e!=.None {return kai.store_error(e)}
    for space in spaces {
        if space==BLOB_PACKS {continue}
        refs,re:=store.ref_list(s,space,context.temp_allocator)
        if re!=.None {return kai.store_error(re)}
        for ref in refs {kai.object_chunks(s,ref.hash,scratch,&seen,&named) or_return}
    }
    live:=make(map[store.Hash]bool,context.temp_allocator)
    for a in named {live[a]=true}
    held:=make(map[store.Hash][dynamic]Pack_Entry,context.temp_allocator)
    for _,x in d.packs {
        entries,known:=held[x.pack]
        if !known {entries=make([dynamic]Pack_Entry,context.temp_allocator)}
        append(&entries,x.entry)
        held[x.pack]=entries
    }
    refs,re:=store.ref_list(s,BLOB_PACKS,context.temp_allocator)
    if re!=.None {return kai.store_error(re)}
    for ref in refs {
        digest:store.Hash
        if !kai.hex_parse(ref.name,digest[:]) {return .Corrupt}
        // None when a later pack holds all of it again.
        entries:=held[digest][:]
        total,alive,count:=0,0,0
        for x in entries {
            total+=x.size
            if live[x.hash] {alive+=x.size;count+=1}
        }
        if total>0 && alive*2>=total {continue}
        key:=pack_key(prefix,digest)
        sync.rw_mutex_lock(&d.packs_lock)
        for x in entries {if !live[x.hash] {delete_key(&d.packs,x.hash)}}
        sync.rw_mutex_unlock(&d.packs_lock)
        if alive>0 {
            slice.sort_by(entries,proc(a,b:Pack_Entry) -> bool {return a.offset<b.offset})
            data,chunks:=pack_read_live(c,key,entries,live,alive,count) or_return
            defer {delete(data);delete(chunks)}
            blob_pack_write(d,s,chunks) or_return
        }
        // Its name goes first: an object nothing names only takes room, until the bucket is listed.
        if e:=store.ref_remove(s,BLOB_PACKS,ref.name);e!=.None {return kai.store_error(e)}
        _=s3_request(c,"DELETE",key) or_return
    }
    return .None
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
