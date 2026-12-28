package store

import "core:os"
import "core:slice"
import "core:sync"
import "core:time"

// Several stores can keep the bytes of their chunks in one place, a lender, so
// what is alike in them is there once. Each store still has a frame for every
// chunk it holds, so what it holds, gives and forgets is its own and no other's:
// the frame of a lent chunk has, instead of its bytes, what they take at the
// lender. Nodes and chunks under LENT_MIN stay in the store.

CODEC_LENT :: 255 // the frame holds a u32le: the bytes the chunk takes at the lender
LENT_MIN :: 1<<10

Lender :: struct {
    data:rawptr,
    // Keeps a chunk its caller checked against address, given as a frame of codec
    // (stored) and as it is (raw). size: what it takes. It is durable after commit.
    put:proc(data:rawptr,address:Hash,codec:u8,stored,raw:[]u8) -> (size:int,error:Error),
    commit:proc(data:rawptr) -> Error,
    // The frame of a chunk, in buffer (CHUNK_MAX bytes) or its own until the next
    // sweep there, as chunk_read_frame gives it.
    read:proc(data:rawptr,address:Hash,buffer:[]u8) -> (stored:[]u8,codec:u8,raw:int,error:Error),
}

@(private) LENT_FILE :: "lent" // of a root: an i64le, what Usage.lent says of it

// Whoever opened s says so before anything else uses it.
lender_set :: proc(s:^Store,l:Lender) -> Error {
    s.state.lender=l
    buffer:[PATH_BYTES]u8
    if _,e:=os.stat(join(&buffer,s.root,LENT_FILE) or_return,context.temp_allocator);e==nil {
        s.state.lent=lent_at(s.root) or_return
        return .None
    }
    s.state.lent=lent(s,nil) or_return
    return .None
}

@(private)
lent_at :: proc(root:string) -> (bytes:i64,error:Error) {
    buffer:[PATH_BYTES]u8
    data,e:=os.read_entire_file(join(&buffer,root,LENT_FILE) or_return,context.temp_allocator)
    if e!=nil || len(data)!=8 {return 0,.None}
    return max(0,i64((^i64le)(raw_data(data))^)),.None
}

// Says to who asks without opening the store what it holds lent. A sweep counts it again.
@(private)
lent_save :: proc(s:^Store) {
    buffer:[PATH_BYTES]u8
    path,e:=join(&buffer,s.root,LENT_FILE)
    if e!=.None {return}
    bytes:=transmute([8]u8)i64le(s.state.lent)
    _=os.write_entire_file(path,bytes[:])
}

// Whether bytes, encoded or not, are of a chunk that is lent.
@(private)
lends :: proc(s:^Store,raw:[]u8) -> bool {
    if s.state.lender.put==nil || len(raw)<LENT_MIN {return false}
    _,e:=node_parse(raw)
    return e!=.None
}

@(private)
lend :: proc(s:^Store,address:Hash,codec:u8,stored,raw:[]u8) -> (payload:[4]u8,error:Error) {
    size:=s.state.lender.put(s.state.lender.data,address,codec,stored,raw) or_return
    sync.atomic_add(&s.state.lent,i64(size))
    return transmute([4]u8)u32le(size),.None
}

// A lent chunk, decoded into all of dst.
@(private)
lent_read :: proc(s:^Store,address:Hash,dst:[]u8) -> Error {
    l:=&s.state.lender
    if l.read==nil {return .Missing}
    c:=coder_take(s) or_return
    defer coder_give(s,c)
    stored,codec,raw:=l.read(l.data,address,c.scratch) or_return
    if raw!=len(dst) {return .Corrupt}
    return frame_decode(c,codec,stored,dst)
}

// Whether a copy s keeps itself is of a chunk it would lend now. With the lock held.
@(private)
lends_copy :: proc(s:^Store,pack:int,l:Location) -> bool {
    if l.codec==CODEC_LENT || l.raw<LENT_MIN || location_dead(s,pack,l) {return false}
    if l.codec!=CODEC_NONE {return true} // no node is encoded
    head,buffer:=l,[4]u8{}
    head.stored=4
    bytes,e:=location_bytes_locked(s,pack,head,buffer[:])
    return e==.None && len(bytes)==4 && (^u32le)(raw_data(bytes))^!=u32le(NODE_MAGIC)
}

// What s holds lent: each address, of its generation and of what it wrote since.
// bytes: what they take at the lender together.
lent :: proc(s:^Store,into:^map[Hash]struct{}) -> (bytes:i64,error:Error) {
    if s==nil || s.state==nil {return 0,.Invalid_Argument}
    sync.mutex_lock(&s.state.lock)
    defer sync.mutex_unlock(&s.state.lock)
    refresh_locked(s) or_return
    return lent_locked(s,into)
}

@(private)
lent_locked :: proc(s:^Store,into:^map[Hash]struct{}) -> (bytes:i64,error:Error) {
    state:=s.state
    add :: proc(s:^Store,into:^map[Hash]struct{},pack:int,l:Location,address:Hash) -> (bytes:i64,error:Error) {
        if l.codec!=CODEC_LENT || location_dead(s,pack,l) {return}
        buffer:[4]u8
        size:=location_bytes_locked(s,pack,l,buffer[:]) or_return
        if len(size)!=4 {return 0,.Corrupt}
        if into!=nil {
            if _,e:=map_insert(into,address,struct{}{});e!=nil {return 0,.Out_Of_Memory}
        }
        copy(buffer[:],size)
        return i64(transmute(u32le)buffer),.None
    }
    g:=&state.generation
    for l,i in g.locations {bytes+=add(s,into,g.map_pack[l.pack],l,g.addresses[i]) or_return}
    for k,i in state.table.keys {
        if k=={} {continue}
        l:=state.table.values[i]
        bytes+=add(s,into,int(l.pack),l,k) or_return
    }
    return
}

// A store as the lender of others: they put and read chunks of it, and its sweep
// is told what they hold (Sweep_Options.chunks).
lender_of :: proc(s:^Store) -> Lender {
    return {
        data=s,
        put=proc(data:rawptr,address:Hash,codec:u8,stored,raw:[]u8) -> (size:int,error:Error) {
            s:=(^Store)(data)
            at:=time.now()._nsec
            batch_enter(s) or_return
            defer batch_leave(s)
            st:=stage_take(s) or_return
            defer stage_give(s,st)
            p:=Put{s=s,stage=st,now=at,codec=codec,stored=stored,plain=codec==CODEC_NONE}
            put_chunk(&p,address,raw) or_return
            stage_write(s,st,at) or_return
            batch_check(s,at) or_return
            held,_:=chunk_stored(s,address)
            return held>0?held:len(stored),.None
        },
        commit=proc(data:rawptr) -> Error {return commit((^Store)(data))},
        read=proc(data:rawptr,address:Hash,buffer:[]u8) -> ([]u8,u8,int,Error) {
            return chunk_read_frame((^Store)(data),address,buffer)
        },
    }
}

// Every chunk s keeps itself, in the order they were written, in allocator.
chunks_list :: proc(s:^Store,allocator:=context.allocator) -> (chunks:[]Hash,error:Error) {
    if s==nil || s.state==nil {return nil,.Invalid_Argument}
    At :: struct {pack:int,offset:u64,address:Hash}
    sync.mutex_lock(&s.state.lock)
    defer sync.mutex_unlock(&s.state.lock)
    refresh_locked(s) or_return
    found,me:=make([dynamic]At,0,len(s.state.generation.locations)+s.state.table.count,s.state.allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    defer delete(found)
    add :: proc(s:^Store,found:^[dynamic]At,pack:int,l:Location,address:Hash) -> bool {
        if l.codec==CODEC_LENT || location_dead(s,pack,l) {return true}
        _,e:=append(found,At{pack,l.offset,address})
        return e==nil
    }
    g:=&s.state.generation
    for l,i in g.locations {if !add(s,&found,g.map_pack[l.pack],l,g.addresses[i]) {return nil,.Out_Of_Memory}}
    for k,i in s.state.table.keys {
        l:=s.state.table.values[i]
        if k!={} && !add(s,&found,int(l.pack),l,k) {return nil,.Out_Of_Memory}
    }
    slice.sort_by(found[:],proc(a,b:At) -> bool {return a.pack!=b.pack?a.pack<b.pack:a.offset<b.offset})
    out,e:=make([]Hash,len(found),allocator)
    if e!=nil {return nil,.Out_Of_Memory}
    for x,i in found {out[i]=x.address}
    return out,.None
}
