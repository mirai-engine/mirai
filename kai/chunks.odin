package kai

import "core:mem"
import "mirai:store"

// Chunks on a connection, the same from a machine to a server (Put) and from a
// server to a machine (Chunks): a count u16, then each chunk as its address,
// its codec u8, its size u32, the size of its frame u32 and the frame as the
// sender's store keeps it, so nothing is encoded again to be sent. Whoever
// receives decodes each one and checks it against its address before it keeps
// it: a chunk of other bytes ends the connection.

CHUNK_HEAD :: size_of(store.Hash)+1+4+4

// Fills messages of kind with chunks of a store and sends each as it fills.
Chunk_Out :: struct {
    c:^Conn,
    kind:Msg,
    prefix:[]u8,  // what each message carries before its count
    buffer:[]u8,  // FRAME_MAX bytes
    scratch:[]u8, // store.CHUNK_MAX bytes
    at,count:int,
    chunks:int,   // sent, with those not flushed yet
    bytes:i64,    // of them, as their stores hold them decoded
}

chunk_out_make :: proc(c:^Conn,kind:Msg,prefix:[]u8,allocator:=context.allocator) -> (out:Chunk_Out,error:Error) {
    buffer,be:=make([]u8,FRAME_MAX,allocator)
    scratch,se:=make([]u8,store.CHUNK_MAX,allocator)
    if be!=nil || se!=nil {
        delete(buffer,allocator)
        delete(scratch,allocator)
        return {},.Out_Of_Memory
    }
    return {c=c,kind=kind,prefix=prefix,buffer=buffer,scratch=scratch,at=2},.None
}

chunk_out_destroy :: proc(out:^Chunk_Out,allocator:=context.allocator) {
    delete(out.buffer,allocator)
    delete(out.scratch,allocator)
    out^={}
}

// Adds the chunk at address of s: Missing when s does not hold it, Unreachable
// when a message that filled could not be sent.
chunk_out_add :: proc(out:^Chunk_Out,s:^store.Store,address:store.Hash) -> Error {
    a:=address
    bytes,codec,size,e:=store.chunk_read_frame(s,address,out.scratch)
    if e!=.None {return e==.Missing?.Missing:store_error(e)}
    if out.at+CHUNK_HEAD+len(bytes)>FRAME_FILL {chunk_out_flush(out) or_return}
    b:=out.buffer[out.at:]
    copy(b,a[:])
    b[32]=codec
    put_u32(b[33:],u32(size))
    put_u32(b[37:],u32(len(bytes)))
    copy(b[CHUNK_HEAD:],bytes)
    out.at+=CHUNK_HEAD+len(bytes)
    out.count+=1
    out.chunks+=1
    out.bytes+=i64(size)
    return .None
}

// Sends what was added since the last message.
chunk_out_flush :: proc(out:^Chunk_Out) -> Error {
    if out.count==0 {return .None}
    out.buffer[0],out.buffer[1]=u8(out.count),u8(out.count>>8)
    sent:=conn_send(out.c,out.kind,out.prefix,out.buffer[:out.at])
    out.at,out.count=2,0
    return sent?.None:.Unreachable
}

// Answers a request for chunks: sends those of addresses that s holds, in
// order, then a Lack of those it does not, then the Ok of id with how many of
// each (u32, u32). only, when given, is all its asker may have of s: an
// address out of it is lacked. False when a send failed.
chunks_serve :: proc(out:^Chunk_Out,id:u32,s:^store.Store,addresses:[]store.Hash,only:^map[store.Hash]struct{}=nil) -> bool {
    head:=transmute([4]u8)u32le(id)
    out.prefix=head[:]
    defer out.prefix=nil
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    sent:=0
    for a in addresses {
        if only!=nil && a not_in only^ {
            append(&lacking,a)
            continue
        }
        #partial switch chunk_out_add(out,s,a) {
        case .None: sent+=1
        case .Unreachable: return false
        case: append(&lacking,a)
        }
    }
    if chunk_out_flush(out)!=.None {return false}
    for k:=0;k<len(lacking);k+=WANT_MAX {
        w:=writer_make(context.temp_allocator)
        addresses_write(&w,lacking[k:min(len(lacking),k+WANT_MAX)])
        if !conn_send(out.c,.Lack,head[:],w.data[:]) {return false}
    }
    counts:struct #packed {sent,lacking:u32le}
    counts.sent,counts.lacking=u32le(sent),u32le(len(lacking))
    return conn_send(out.c,.Ok,head[:],mem.ptr_to_bytes(&counts))
}

// Keeps the chunks of one message in s, each checked against its address;
// those s holds already are read past. raw: store.CHUNK_MAX bytes. Corrupt
// for a body that does not parse or a chunk that is not what its address
// says, which nothing of is kept.
chunks_take :: proc(s:^store.Store,r:^Reader,raw:[]u8) -> (chunks:int,bytes:i64,error:Error) {
    count:=int(read_value(r,u16le))
    into,begun:=store.receive_begin(s)
    if begun!=.None {return 0,0,store_error(begun)}
    defer if e:=store.receive_end(&into);e!=.None && error==.None {error=store_error(e)}
    for _ in 0..<count {
        address,codec,size,stored,parsed:=chunk_sent(r)
        if !parsed {return chunks,bytes,.Corrupt}
        if store.chunk_here(s,address) {continue}
        e:=store.receive_chunk(&into,address,codec,stored,raw[:size])
        if e==.Invalid_Argument || e==.Corrupt {return chunks,bytes,.Corrupt}
        if e!=.None {return chunks,bytes,store_error(e)}
        chunks+=1
        bytes+=i64(size)
    }
    if r.short || r.at!=len(r.data) {return chunks,bytes,.Corrupt}
    return chunks,bytes,.None
}

// One chunk as a message carries it: its address, how it is stored, its
// size raw and its stored bytes.
chunk_sent :: proc(r:^Reader) -> (address:store.Hash,codec:u8,size:int,stored:[]u8,ok:bool) {
    address=read_value(r,store.Hash)
    codec=read_value(r,u8)
    size=int(read_value(r,u32le))
    stored=read_bytes(r,int(read_value(r,u32le)))
    return address,codec,size,stored,!r.short && size>0 && size<=store.CHUNK_MAX
}

// Whether a body is the chunks of one message, read whole and none kept.
chunks_skip :: proc(r:^Reader) -> bool {
    count:=int(read_value(r,u16le))
    for _ in 0..<count {
        if _,_,_,_,parsed:=chunk_sent(r);!parsed {return false}
    }
    return !r.short && r.at==len(r.data)
}

// The addresses of a body that is a count u16 and that many addresses, at
// most WANT_MAX: nil when it is not one.
addresses_read :: proc(r:^Reader) -> []store.Hash {
    count:=int(read_value(r,u16le))
    if r.short || count>WANT_MAX {
        r.short=true
        return nil
    }
    bytes:=read_bytes(r,count*size_of(store.Hash))
    if r.short {return nil}
    return mem.slice_data_cast([]store.Hash,bytes)
}

// What addresses_read reads.
addresses_write :: proc(w:^Writer,addresses:[]store.Hash) {
    write_value(w,u16le(len(addresses)))
    write_bytes(w,mem.slice_data_cast([]u8,addresses))
}

// One ranged read of an object that covers the wanted spans [first, first+count).
Span_Read :: struct {offset,size:i64,first,count:int}

// Covers sorted, disjoint spans of {offset, size} with few reads: a gap of at most slack
// is read through, and a read stops growing at most bytes unless one span is larger.
reads_merge :: proc(spans:[][2]i64,slack,most:i64,out:^[dynamic]Span_Read) -> Error {
    clear(out)
    for s,i in spans {
        if s[0]<0 || s[1]<=0 || s[0]>max(i64)-s[1] ||
           i>0 && s[0]<spans[i-1][0]+spans[i-1][1] {return .Invalid_Argument}
        if n:=len(out);n>0 {
            r:=&out[n-1]
            if s[0]-(r.offset+r.size)<=slack && s[0]+s[1]-r.offset<=most {
                r.size=s[0]+s[1]-r.offset
                r.count+=1
                continue
            }
        }
        if _,e:=append(out,Span_Read{s[0],s[1],i,1});e!=nil {return .Out_Of_Memory}
    }
    return .None
}

@(private)
put_u32 :: proc(out:[]u8,v:u32) {
    for k in 0..<4 {out[k]=u8(v>>(8*uint(k)))}
}
