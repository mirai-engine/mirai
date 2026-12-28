package hub

import "base:runtime"
import "core:log"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:store"

// The bytes of what the repositories and the releases of the server hold, each
// chunk once however many of them hold it (store.Lender). Which chunks a
// repository holds is said by its own store, and what is given to whom is asked
// of that store as if it had them, so nothing here is a grant. A private overlay
// and the cache of a team keep their own.
//
// With a bucket the bytes go there in packs and leave the disk, which keeps what
// names them and what is still too little for a pack. Whoever downloads reads
// the bucket (packed_answer), and what does not is read there by the server.
Pool :: struct {
    s:store.Store,
    open:bool,
    inner:store.Lender,  // s itself
    bucket:^S3_Client,   // nil: the disk keeps every byte
    lock:sync.RW_Mutex,  // of the four that follow
    packs:map[store.Hash]Pack_Location,
    again:map[store.Hash]i64, // chunks of packs that a store put again, ns: it may not say yet that it holds them
    gone:map[store.Hash]struct{}, // removed for good since the pass under way began
    lists:sync.Mutex,    // of what the disk says of each pack; taken before lock
    sealed,compacted:int, // packs, by the pass under way
    waiting:i64,  // atomic: bytes put on the disk since the last pass
    put_at:i64,   // atomic: when the last of them was, ns
}

@(private) POOL_PACKS :: "packs" // of the refs of s: a pack's name to its Pack_Head and its entries

@(private)
Pack_Head :: struct #packed {
    bucket:store.Hash, // which has it (pool_bucket)
    size:i64le,
}

// The name of a bucket to what is kept there: another is told from it as the server starts.
@(private)
pool_bucket :: proc(c:^S3_Client) -> store.Hash {
    text:=strings.concatenate({c.cfg.endpoint,"\n",c.cfg.bucket,"\n",c.cfg.prefix},context.temp_allocator)
    return store.address_of_bytes(transmute([]u8)text)
}

@(private)
pool_root :: proc(sv:^Server) -> string {return strings.concatenate({sv.root,"/content"},context.temp_allocator)}

@(private)
pool_open :: proc(sv:^Server) -> bool {
    p:=&sv.pool
    heap:=runtime.heap_allocator()
    e:store.Error
    if p.s,e=store.open(pool_root(sv),heap);e!=.None {return false}
    p.open=true
    p.inner=store.lender_of(&p.s)
    p.packs=make(map[store.Hash]Pack_Location,heap)
    p.again=make(map[store.Hash]i64,heap)
    p.gone=make(map[store.Hash]struct{},heap)
    refs,re:=store.ref_list(&p.s,POOL_PACKS,context.temp_allocator)
    if re!=.None {return false}
    if sv.options.s3!={} {p.bucket=&sv.s3}
    for ref in refs {
        pack:store.Hash
        head,entries,le:=pool_pack_list(p,ref.hash)
        // What was put in a bucket is nowhere else.
        if le!=.None || !kai.hex_parse(ref.name,pack[:]) || p.bucket==nil || head.bucket!=pool_bucket(p.bucket) {return false}
        for x in entries {p.packs[x.hash]={pack,x}}
    }
    return true
}

@(private)
pool_close :: proc(sv:^Server) {
    p:=&sv.pool
    if p.open {store.close(&p.s)}
    delete(p.packs)
    delete(p.again)
    delete(p.gone)
    p^={}
}

// Has a store of the server keep its bytes in the pool.
@(private)
pool_lend :: proc(sv:^Server,s:^store.Store) -> store.Error {
    return store.lender_set(s,{
        data=&sv.pool,
        put=proc(data:rawptr,address:store.Hash,codec:u8,stored,raw:[]u8) -> (size:int,error:store.Error) {
            p:=(^Pool)(data)
            if p.bucket!=nil {
                sync.rw_mutex_lock(&p.lock)
                defer sync.rw_mutex_unlock(&p.lock)
                if x,held:=p.packs[address];held {
                    p.again[address]=time.now()._nsec
                    return int(x.stored),.None
                }
            }
            size,error=p.inner.put(p.inner.data,address,codec,stored,raw)
            sync.atomic_add(&p.waiting,i64(size))
            sync.atomic_store(&p.put_at,time.now()._nsec)
            return
        },
        commit=proc(data:rawptr) -> store.Error {
            p:=(^Pool)(data)
            return p.inner.commit(p.inner.data)
        },
        read=proc(data:rawptr,address:store.Hash,buffer:[]u8) -> (stored:[]u8,codec:u8,raw:int,error:store.Error) {
            p:=(^Pool)(data)
            stored,codec,raw,error=p.inner.read(p.inner.data,address,buffer)
            if error!=.Missing || p.bucket==nil {return}
            sync.rw_mutex_shared_lock(&p.lock)
            x,held:=p.packs[address]
            sync.rw_mutex_shared_unlock(&p.lock)
            if !held || int(x.stored)>len(buffer) {return}
            if _,e:=s3_request(p.bucket,"GET",pack_key(p.bucket,x.pack),i64(x.offset),buffer[:x.stored]);e!=.None {return nil,0,0,.Io}
            return buffer[:x.stored],x.codec,int(x.raw),.None
        },
    })
}

// What the disk says of a pack, its entries in the temp allocator.
@(private)
pool_pack_list :: proc(p:^Pool,address:store.Hash) -> (head:Pack_Head,entries:[]Pack_Entry,error:kai.Error) {
    o,e:=store.object_open(&p.s,address)
    if e!=.None {return {},nil,kai.store_error(e)}
    defer store.object_close(&o)
    total:=int(store.object_size(&o))
    if total<size_of(head) || (total-size_of(head))%size_of(Pack_Entry)!=0 {return {},nil,.Corrupt}
    bytes,me:=make([]u8,total,context.temp_allocator)
    if me!=nil {return {},nil,.Out_Of_Memory}
    if re:=store.object_read(&o,0,bytes);re!=.None {return {},nil,kai.store_error(re)}
    mem.copy(&head,raw_data(bytes),size_of(head))
    return head,slice.reinterpret([]Pack_Entry,bytes[size_of(head):]),.None
}

@(private)
pool_pack_write :: proc(p:^Pool,pack:store.Hash,size:i64,entries:[]Pack_Entry) -> kai.Error {
    head:=Pack_Head{pool_bucket(p.bucket),i64le(size)}
    bytes,me:=slice.concatenate([][]u8{mem.ptr_to_bytes(&head),slice.to_bytes(entries)},context.temp_allocator)
    if me!=nil {return .Out_Of_Memory}
    address,e:=store.put(&p.s,bytes)
    if e==.None {e=store.ref_set(&p.s,POOL_PACKS,id_text(pack),address)}
    if e==.None {e=store.commit(&p.s)}
    return kai.store_error(e)
}

// A pack is in the bucket: what it holds is read there from now on.
@(private)
pool_packs_add :: proc(p:^Pool,pack:store.Hash,size:i64,entries:[]Pack_Entry) -> kai.Error {
    sync.mutex_lock(&p.lists)
    defer sync.mutex_unlock(&p.lists)
    pool_pack_write(p,pack,size,entries) or_return
    sync.rw_mutex_lock(&p.lock)
    defer sync.rw_mutex_unlock(&p.lock)
    for x in entries {
        if x.hash in p.gone {continue}
        if _,e:=map_insert(&p.packs,x.hash,Pack_Location{pack,x});e!=nil {return .Out_Of_Memory}
    }
    return .None
}

@(private)
pool_pack_forget :: proc(p:^Pool,pack:store.Hash) -> kai.Error {
    sync.mutex_lock(&p.lists)
    defer sync.mutex_unlock(&p.lists)
    e:=store.ref_remove(&p.s,POOL_PACKS,id_text(pack))
    if e==.None {e=store.commit(&p.s)}
    return kai.store_error(e)
}

// Takes chunks removed for good out of what the disk says of the packs, so nothing
// gives them any more; the next pass writes those packs again without them.
@(private)
pool_packs_purge :: proc(p:^Pool,dead,held:^map[store.Hash]struct{}) -> kai.Error {
    if p.bucket==nil || len(dead)==0 {return .None}
    sync.mutex_lock(&p.lists)
    defer sync.mutex_unlock(&p.lists)
    packs:=make(map[store.Hash]struct{},context.temp_allocator)
    {
        sync.rw_mutex_lock(&p.lock)
        defer sync.rw_mutex_unlock(&p.lock)
        for a in dead {
            if a in held {continue}
            p.gone[a]={}
            if x,there:=p.packs[a];there {packs[x.pack]={}}
            delete_key(&p.packs,a)
        }
    }
    for pack in packs {
        address,e:=store.ref_get(&p.s,POOL_PACKS,id_text(pack))
        if e!=.None {return kai.store_error(e)}
        head,entries:=pool_pack_list(p,address) or_return
        kept:=0
        for x in entries {if x.hash not_in dead || x.hash in held {entries[kept]=x;kept+=1}}
        pool_pack_write(p,pack,i64(head.size),entries[:kept]) or_return
    }
    return .None
}

// What a chunk put moments ago waits for the store that put it to say it holds it.
@(private) POOL_PUT :: 30*time.Minute

// The chunks the stores of the server hold, in the heap; whole is false while one
// of them does not say.
@(private)
pool_held :: proc(sv:^Server) -> (held:map[store.Hash]struct{},whole:bool) {
    held=make(map[store.Hash]struct{},runtime.heap_allocator())
    places:[]Store_Place
    places,whole=stores_kept(sv)
    if !whole {return}
    for x in places {
        if x.repo==kai.CACHE {continue} // it lends nothing
        k,_:=store_take(sv,x.team,x.repo)
        if k==nil {return held,false}
        _,e:=store.lent(&k.s,&held)
        store_done(sv,k)
        if e!=.None {return held,false}
    }
    return held,true
}

// Frees the chunks of the disk no store of the server holds, or that the bucket
// has. Nothing goes while one of them does not say what it holds. dead: chunks
// removed for good, which go however fresh.
@(private)
pool_sweep :: proc(sv:^Server,at:time.Time,swept:^Swept,dead:map[store.Hash]struct{}={},reclaim:=false) {
    p:=&sv.pool
    if !p.open {return}
    held,whole:=pool_held(sv)
    defer delete(held)
    dead:=dead
    if !whole || pool_packs_purge(p,&dead,&held)!=.None {swept_left(swept,.Unreadable);return}
    if p.bucket!=nil {
        sync.rw_mutex_shared_lock(&p.lock)
        for a in p.packs {delete_key(&held,a)}
        sync.rw_mutex_shared_unlock(&p.lock)
    }
    // The teams were told already what left their own stores.
    own:Swept
    sweep_store(&p.s,nil,{now=at,reclaim=reclaim || sv.options.sweep_reclaim,since=time.time_add(at,-POOL_PUT),
                wait=true,whole=true,chunks=held,dead=dead,reserve=reserve_of(sv,&p.s)},&own)
    if own.reason!=.None {swept_left(swept,own.reason)}
    swept.incomplete+=own.incomplete
}

// Whether enough waits for the bucket, from uploads that ended, to go before the next sweep.
@(private)
pool_waits :: proc(p:^Pool) -> bool {
    return p.bucket!=nil && sync.atomic_load(&p.waiting)>=PACK_LEAST &&
           time.now()._nsec-sync.atomic_load(&p.put_at)>=i64(POOL_QUIET)
}
@(private) POOL_QUIET :: 10*time.Second

// Brings the bucket up to date: packs that are mostly dead, or hold anything
// removed for good, are written again, and what the disk alone has goes there.
// least: fewer bytes than that stay on the disk. A failure of the bucket leaves
// the rest to the next pass. No lock of the server is held while it sends.
server_packs :: proc(sv:^Server,now:=time.Time{},least:=PACK_LEAST) -> (sealed,compacted:int,error:kai.Error) {
    p:=&sv.pool
    if p.bucket==nil {return}
    at:=(now=={}?time.now():now)._nsec
    p.sealed,p.compacted=0,0
    sync.atomic_store(&p.waiting,0)
    error=pool_pass(sv,p,at,least)
    if error!=.None {log.warnf("the bucket is not up to date: %s",kai.error_text(error))}
    return p.sealed,p.compacted,error
}

@(private)
pool_pass :: proc(sv:^Server,p:^Pool,at:i64,least:int) -> kai.Error {
    sync.rw_mutex_lock(&p.lock)
    clear(&p.gone)
    sync.rw_mutex_unlock(&p.lock)
    held:map[store.Hash]struct{}
    whole:bool
    {
        sync.rw_mutex_shared_lock(&sv.fence)
        defer sync.rw_mutex_shared_unlock(&sv.fence)
        held,whole=pool_held(sv)
    }
    defer delete(held)
    if !whole {return .Io}
    b:Pack_Batch
    defer pack_batch_destroy(&b)
    refs,e:=store.ref_list(&p.s,POOL_PACKS,context.temp_allocator)
    if e!=.None {return kai.store_error(e)}
    for ref in refs {
        if sync.atomic_load(&sv.stopping) {return .None}
        pack:store.Hash
        if !kai.hex_parse(ref.name,pack[:]) {return .Corrupt}
        address,ge:=store.ref_get(&p.s,POOL_PACKS,ref.name)
        if ge!=.None {return kai.store_error(ge)}
        head,entries:=pool_pack_list(p,address) or_return
        size:=i64(head.size)
        live:=make([dynamic]Pack_Entry,0,len(entries),context.temp_allocator)
        said,alive:i64
        {
            sync.rw_mutex_lock(&p.lock)
            defer sync.rw_mutex_unlock(&p.lock)
            wanted :: proc(p:^Pool,held:^map[store.Hash]struct{},pack:store.Hash,x:Pack_Entry,at:i64) -> bool {
                if there,ok:=p.packs[x.hash];!ok || there.pack!=pack {return false}
                put,again:=p.again[x.hash]
                return x.hash in held || again && at-put<i64(POOL_PUT)
            }
            for x in entries {
                said+=i64(x.stored)
                if wanted(p,&held,pack,x,at) {alive+=i64(x.stored)}
            }
            if said==size && alive*2>=size {continue}
            // Who puts one of the others from now on sends its bytes.
            for x in entries {
                if wanted(p,&held,pack,x,at) {append(&live,x)}
                else if there,ok:=p.packs[x.hash];ok && there.pack==pack {delete_key(&p.packs,x.hash)}
            }
        }
        slice.sort_by(live[:],proc(a,b:Pack_Entry) -> bool {return a.offset<b.offset})
        pack_live_add(p,&b,pack,live[:]) or_return
        append(&b.replaced,pack)
    }
    // In the order they were sent, so what follows in a file does in a pack.
    chunks,ce:=store.chunks_list(&p.s,runtime.heap_allocator())
    defer delete(chunks,runtime.heap_allocator())
    if ce!=.None {return kai.store_error(ce)}
    scratch:=kai.scratch_make()
    for a in chunks {
        if sync.atomic_load(&sv.stopping) {return .None}
        if a not_in held {continue}
        sync.rw_mutex_shared_lock(&p.lock)
        there:=a in p.packs
        sync.rw_mutex_shared_unlock(&p.lock)
        if there {continue}
        stored,codec,raw,re:=store.chunk_read_frame(&p.s,a,scratch)
        if re!=.None {continue} // a sweep took it since
        pack_batch_add(p,&b,a,codec,stored,raw) or_return
    }
    if len(b.bytes)>=least || len(b.replaced)>0 {pack_batch_seal(p,&b) or_return}
    sync.rw_mutex_lock(&p.lock)
    defer sync.rw_mutex_unlock(&p.lock)
    for a,put in p.again {if at-put>=i64(POOL_PUT) {delete_key(&p.again,a)}}
    return .None
}

// Reads chunks of a store of the server in their order, those the bucket has in few
// reads of many each: a read for every chunk would make a process and a connection of
// each. In the temp allocator, but for what chunks_end frees.
Chunks_Read :: struct {
    p:^Pool,
    s:^store.Store,
    chunks:[]store.Entry,
    at:int,                      // the next one
    places:[dynamic]Pack_Entry,  // of those read for, from first on; stored 0: not of the bucket
    first:int,
    from:i64,                    // of bytes in their pack
    bytes:[dynamic]u8,
    raw:[]u8,
}

@(private) CHUNKS_READ_MOST :: 4<<20 // of a pack at once: each download holds that much

chunks_begin :: proc(sv:^Server,s:^store.Store,chunks:[]store.Entry) -> Chunks_Read {
    return {p=&sv.pool,s=s,chunks=chunks,raw=kai.scratch_make(),places=make([dynamic]Pack_Entry,context.temp_allocator)}
}

chunks_end :: proc(r:^Chunks_Read) {delete(r.bytes)}

// The bytes of the next chunk, until the one after.
chunks_next :: proc(r:^Chunks_Read) -> (bytes:[]u8,error:kai.Error) {
    if r.at>=len(r.chunks) || len(r.raw)<store.CHUNK_MAX {return nil,.Invalid_Argument}
    if r.at==r.first+len(r.places) {chunks_ahead(r) or_return}
    x,want:=r.places[r.at-r.first],r.chunks[r.at]
    if x.stored==0 {
        e:store.Error
        bytes,e=store.chunk_read(r.s,want.address,r.raw)
        if e!=.None {return nil,kai.store_error(e)}
    } else {
        if int(x.raw)>len(r.raw) {return nil,.Corrupt}
        bytes=r.raw[:x.raw]
        stored:=r.bytes[i64(x.offset)-r.from:][:x.stored]
        if store.chunk_decode(&r.p.s,x.codec,stored,bytes)!=.None || store.address_of_bytes(bytes)!=want.address {return nil,.Corrupt}
    }
    if u64(len(bytes))!=want.size {return nil,.Corrupt}
    r.at+=1
    return bytes,.None
}

// Reads what one pack has of the chunks that follow, in whatever order it has them.
@(private)
chunks_ahead :: proc(r:^Chunks_Read) -> kai.Error {
    clear(&r.places)
    r.first=r.at
    pack:store.Hash
    lo,hi:i64
    {
        sync.rw_mutex_shared_lock(&r.p.lock)
        defer sync.rw_mutex_shared_unlock(&r.p.lock)
        for c in r.chunks[r.at:] {
            x,held:=r.p.packs[c.address]
            if !held || store.chunk_here(&r.p.s,c.address) {x={}}
            else {
                from,to:=i64(x.offset),i64(x.offset)+i64(x.stored)
                if pack=={} {pack,lo,hi=x.pack,from,to}
                else if x.pack!=pack || max(hi,to)-min(lo,from)>CHUNKS_READ_MOST ||
                        from-hi>PACK_READ_SLACK || lo-to>PACK_READ_SLACK {break}
                lo,hi=min(lo,from),max(hi,to)
            }
            if _,e:=append(&r.places,x.entry);e!=nil {return .Out_Of_Memory}
        }
    }
    if pack=={} {return .None}
    r.from=lo
    if resize(&r.bytes,int(hi-lo))!=nil {return .Out_Of_Memory}
    _=s3_request(r.p.bucket,"GET",pack_key(r.p.bucket,pack),lo,r.bytes[:]) or_return
    return .None
}
