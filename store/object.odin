package store

import "base:runtime"
import "core:sync"
import "core:time"
import "mirai:std/jobs"

// Puts cut bytes into chunks, look each one up and append only the missing
// ones to this value's pack, gathered into one write per stage. A chunk found
// already stored is named without writing; when its copy is older than a
// quarter of GRACE a Touch frame refreshes it, so a sweep keeps it. Nothing is
// visible to other values until commit.

// An object being put; put_finish ends it. With a worker of a job system,
// the bytes are cut on the caller's thread, in order, and each chunk is hashed,
// looked up and appended by a job; the leaves join the tree in the order of the
// cuts, so the object is the same as one put on one thread.
Put :: struct {
    s:^Store,
    builder:^Object_Writer,
    stage:^Stage,
    now:i64,
    worker:jobs.Worker_Ref,
    batches:^Put_Batches,
    codec:u8,    // of stored, the frame of the chunk chunk_put_frame is given
    stored:[]u8,
    plain:bool,  // the chunk is kept as its bytes, with no try to encode it
}

// Two runs of cut chunks: one the jobs work on while the caller cuts the other.
@(private)
Put_Batches :: struct {
    bytes:[2][]u8,
    chunks:[2][dynamic]Put_Chunk,
    used:[2]int,
    turn:int,
    counter:jobs.Counter,
    pending:bool, // the jobs of the other run are queued
}

@(private)
Put_Chunk :: struct {
    s:^Store,
    now:i64,
    bytes:[]u8,
    address:Hash,
    error:Error,
}

@(private) PUT_RUN :: 16*CHUNK_MAX // bytes of a run of chunks

// Puts bytes as an object of one group, without committing.
put :: proc(s:^Store,data:[]u8,now:Maybe(time.Time)=nil,worker:=jobs.Worker_Ref{}) -> (address:Hash,error:Error) {
    if s==nil || s.state==nil {return {},.Invalid_Argument}
    at:=(now.? or_else time.now())._nsec
    if len(data)<=CHUNK_MAX && chunk_cut(data)==len(data) {
        // One chunk and a root of one entry, as the builder makes them.
        batch_enter(s) or_return
        defer batch_leave(s)
        st:=stage_take(s) or_return
        defer stage_give(s,st)
        p:=Put{s=s,stage=st,now=at}
        entries:[1]Entry
        count:=0
        if len(data)>0 {
            entries[0]={address=address_of_bytes(data),size=u64(len(data))}
            count=1
            put_chunk(&p,entries[0].address,data) or_return
        }
        groups:=[1]Group{{count=u32(count)}}
        buffer:[size_of(Node)+size_of(Entry)+size_of(Group)]u8
        node:=node_encode(buffer[:],0,entries[:count],groups[:]) or_return
        address=address_of_bytes(node)
        put_chunk(&p,address,node) or_return
        stage_write(s,st,at) or_return
        batch_check(s,at) or_return
        return address,.None
    }
    p:=put_begin(s,now,worker) or_return
    if e:=put_write(&p,data);e!=.None {
        put_abandon(&p)
        return {},e
    }
    address,_,error=put_finish(&p)
    return
}

put_begin :: proc(s:^Store,now:Maybe(time.Time)=nil,worker:=jobs.Worker_Ref{}) -> (p:Put,error:Error) {
    if s==nil || s.state==nil {return {},.Invalid_Argument}
    p.now=(now.? or_else time.now())._nsec
    p.worker=worker
    batch_enter(s) or_return
    p.stage,error=stage_take(s)
    if error!=.None {
        batch_leave(s)
        return {},error
    }
    p.s=s
    sync.mutex_lock(&s.state.lock)
    if n:=len(s.state.builders);n>0 {p.builder=pop(&s.state.builders)}
    sync.mutex_unlock(&s.state.lock)
    if p.builder==nil {
        b,e:=new(Object_Writer,s.state.allocator)
        if e!=nil {
            put_abandon(&p)
            return {},.Out_Of_Memory
        }
        if object_writer_init(b,{},s.state.allocator)!=.None {
            free(b,s.state.allocator)
            put_abandon(&p)
            return {},.Out_Of_Memory
        }
        p.builder=b
    }
    return p,.None
}

// Gives the next bytes of the object.
put_write :: proc(p:^Put,data:[]u8) -> Error {
    p.builder.tree.sink={procedure=put_sink,data=p}
    if p.worker.system==nil {return object_write(p.builder,data)}
    b:=p.builder
    if !b.started {
        tree_group(&b.tree,0,0) or_return
        b.started=true
    }
    chunker_feed(&b.chunker,data) or_return
    for chunk in chunker_next(&b.chunker) {put_run_add(p,chunk) or_return}
    return .None
}

// Copies a cut chunk into the run being filled, handing the run to jobs when full.
@(private)
put_run_add :: proc(p:^Put,chunk:[]u8) -> Error {
    if p.batches==nil {
        b,e:=new(Put_Batches,p.s.state.allocator)
        if e!=nil {return .Out_Of_Memory}
        p.batches=b
        for k in 0..<2 {
            bytes,f:=make([]u8,PUT_RUN,p.s.state.allocator)
            if f!=nil {return .Out_Of_Memory}
            b.bytes[k]=bytes
            b.chunks[k]=make([dynamic]Put_Chunk,0,0,p.s.state.allocator)
        }
    }
    b:=p.batches
    if b.used[b.turn]+len(chunk)>PUT_RUN {put_run_dispatch(p) or_return}
    at:=b.used[b.turn]
    copy(b.bytes[b.turn][at:],chunk)
    b.used[b.turn]+=len(chunk)
    if _,e:=append(&b.chunks[b.turn],Put_Chunk{s=p.s,now=p.now,bytes=b.bytes[b.turn][at:][:len(chunk)]});e!=nil {return .Out_Of_Memory}
    return .None
}

// Waits for the jobs of the other run and adds its leaves in order, then
// queues the jobs of this one and turns to the other.
@(private)
put_run_dispatch :: proc(p:^Put) -> Error {
    b:=p.batches
    put_run_settle(p) or_return
    js:=p.worker.system
    for &c in b.chunks[b.turn] {jobs.run(js,p.worker.worker,.Frame,put_chunk_job,&c,&b.counter)}
    b.pending=len(b.chunks[b.turn])>0
    b.turn=1-b.turn
    b.used[b.turn]=0
    clear(&b.chunks[b.turn])
    return .None
}

// Waits for the queued run and adds its leaves to the tree in the order of the cuts.
@(private)
put_run_settle :: proc(p:^Put) -> Error {
    b:=p.batches
    if b==nil || !b.pending {return .None}
    jobs.wait(p.worker.system,p.worker.worker,&b.counter)
    b.pending=false
    other:=1-b.turn
    for c in b.chunks[other] {
        c.error or_return
        tree_put_leaf(&p.builder.tree,c.address,u64(len(c.bytes))) or_return
    }
    return .None
}

@(private)
put_chunk_job :: proc(c:^Put_Chunk,worker:int) {
    c.address=address_of_bytes(c.bytes)
    st,error:=stage_take(c.s)
    if error!=.None {
        c.error=error
        return
    }
    defer stage_give(c.s,st)
    p:=Put{s=c.s,stage=st,now=c.now}
    if c.error=put_chunk(&p,c.address,c.bytes);c.error!=.None {return}
    c.error=stage_write(c.s,st,c.now)
}

// Gives a container chunk of a native asset as the next group, cut where its
// writer says.
put_native :: proc(p:^Put,tag,index:u32,align:u8,data:[]u8,cuts:[]int) -> Error {
    p.builder.tree.sink={procedure=put_sink,data=p}
    p.builder.started=true
    return tree_put_native(&p.builder.tree,tag,index,align,data,cuts)
}

// Gives the next bytes of the object as one chunk, up to CHUNK_MAX, kept as they
// are: for bytes that are encoded already and whose parts their caller knows.
// An object is given whole this way or through put_write.
put_piece :: proc(p:^Put,data:[]u8) -> Error {
    put_piece_start(p) or_return
    p.plain=true
    defer p.plain=false
    return tree_put_chunk(&p.builder.tree,data)
}

// The same for a chunk its caller keeps somewhere else: the object names it, and
// reading it here is Missing.
put_piece_elsewhere :: proc(p:^Put,address:Hash,size:int) -> Error {
    put_piece_start(p) or_return
    return tree_put_leaf(&p.builder.tree,address,u64(size))
}

@(private)
put_piece_start :: proc(p:^Put) -> Error {
    b:=p.builder
    b.tree.sink={procedure=put_sink,data=p}
    if b.started {return .None}
    b.started=true
    return tree_group(&b.tree,0,0)
}

// Ends the object: its root's address and the bytes under it.
put_finish :: proc(p:^Put,meta:[]u8={}) -> (address:Hash,total:u64,error:Error) {
    defer put_abandon(p)
    p.builder.tree.sink={procedure=put_sink,data=p}
    if p.worker.system!=nil && p.builder.started {
        b:=p.builder
        chunker_end(&b.chunker)
        for chunk in chunker_next(&b.chunker) {put_run_add(p,chunk) or_return}
        if p.batches!=nil {
            put_run_dispatch(p) or_return
            put_run_settle(p) or_return
        }
    }
    address,total=object_finish(p.builder,meta) or_return
    stage_write(p.s,p.stage,p.now) or_return
    batch_check(p.s,p.now) or_return
    return
}

// Gives back what a put holds; what it already wrote stays for the batch,
// which commit ends.
put_abandon :: proc(p:^Put) {
    if p.s==nil {return}
    s:=p.s
    if b:=p.batches;b!=nil {
        if b.pending {jobs.wait(p.worker.system,p.worker.worker,&b.counter)}
        for k in 0..<2 {
            delete(b.bytes[k],s.state.allocator)
            delete(b.chunks[k])
        }
        free(b,s.state.allocator)
    }
    if p.builder!=nil {
        object_writer_reset(p.builder)
        sync.mutex_lock(&s.state.lock)
        _,e:=append(&s.state.builders,p.builder)
        sync.mutex_unlock(&s.state.lock)
        if e!=nil {
            object_writer_destroy(p.builder)
            free(p.builder,s.state.allocator)
        }
    }
    stage_give(s,p.stage)
    batch_leave(s)
    p^={}
}

@(private)
put_sink :: proc(data:rawptr,kind:Chunk_Kind,address:Hash,bytes:[]u8) -> Error {
    return put_chunk((^Put)(data),address,bytes)
}

@(private)
put_chunk :: proc(p:^Put,address:Hash,bytes:[]u8) -> Error {
    for f in p.stage.frames {
        if f.head.kind==.Chunk && f.head.address==address {return .None}
    }
    s:=p.s
    state:=s.state
    sync.mutex_lock(&state.lock)
    w:=&state.writer
    pack,location,found:=lookup_locked(s,address)
    touch:=false
    if found {
        touch=p.now-location.time>i64(GRACE/4)
        if _,e:=append(&w.deduped,Deduped{address=address,pack=state.packs[pack].id,location=location});e!=nil {
            sync.mutex_unlock(&state.lock)
            return .Out_Of_Memory
        }
    }
    sync.mutex_unlock(&state.lock)
    if found {
        if !touch {return .None}
        if location.codec==CODEC_LENT { // it is touched there too
            _=lend(s,address,CODEC_NONE,bytes,bytes) or_return
        }
        return stage_frame(p.stage,.Touch,address,nil)
    }
    if lends(s,bytes) {
        codec,stored:=p.codec,p.stored
        if codec==CODEC_NONE {
            stored=bytes
            if !p.plain {
                if p.stage.coder==nil {p.stage.coder=coder_new(s) or_return}
                codec,stored=frame_encode(p.stage.coder,bytes)
            }
        }
        payload:=lend(s,address,codec,stored,bytes) or_return
        return stage_frame(p.stage,.Chunk,address,payload[:],0,CODEC_LENT,len(bytes))
    }
    if p.codec!=CODEC_NONE {
        // What a peer sent encoded is kept so; it is a node only if it decoded to one.
        if _,e:=node_parse(bytes);e!=.None {
            stage_frame(p.stage,.Chunk,address,p.stored,0,p.codec,len(bytes)) or_return
        } else {
            stage_frame(p.stage,.Chunk,address,bytes) or_return
        }
    } else if p.plain {
        stage_frame(p.stage,.Chunk,address,bytes) or_return
    } else {
        if p.stage.coder==nil {p.stage.coder=coder_new(s) or_return}
        codec,stored:=frame_encode(p.stage.coder,bytes)
        stage_frame(p.stage,.Chunk,address,stored,0,codec,len(bytes)) or_return
    }
    if len(p.stage.bytes)>=STAGE_BYTES {
        stage_write(s,p.stage,p.now) or_return
        stage_reset(p.stage)
    }
    return .None
}

// Commits a batch that grew past BATCH_MAX.
@(private)
batch_check :: proc(s:^Store,now:i64) -> Error {
    state:=s.state
    sync.mutex_lock(&state.lock)
    defer sync.mutex_unlock(&state.lock)
    if state.writer.pending<BATCH_MAX {return .None}
    return commit_locked(s,now)
}

// Whether the chunk at address is stored.
chunk_has :: proc(s:^Store,address:Hash) -> bool {
    if s==nil || s.state==nil {return false}
    sync.mutex_lock(&s.state.lock)
    defer sync.mutex_unlock(&s.state.lock)
    // Another value may have tombstoned it, or a sweep dropped it: the root is read again first.
    if read_index_locked(s)!=.None {return false}
    _,_,found:=lookup_locked(s,address)
    return found
}

// Whether this value knows the chunk at address is stored, without reading the
// root again: what it wrote and what it read last. For a walk that looks up
// every chunk of an object after one chunk_has.
chunk_here :: proc(s:^Store,address:Hash) -> bool {
    if s==nil || s.state==nil {return false}
    sync.mutex_lock(&s.state.lock)
    defer sync.mutex_unlock(&s.state.lock)
    _,_,found:=lookup_locked(s,address)
    return found
}

// The bytes the chunk at address takes as this value keeps it, encoded or
// not: what sending it as it is costs whoever takes it. Asked as chunk_here.
chunk_stored :: proc(s:^Store,address:Hash) -> (bytes:int,found:bool) {
    if s==nil || s.state==nil {return}
    sync.mutex_lock(&s.state.lock)
    defer sync.mutex_unlock(&s.state.lock)
    pack,location:=lookup_locked(s,address) or_return
    if location.codec==CODEC_LENT {
        buffer:[4]u8
        size,e:=location_bytes_locked(s,pack,location,buffer[:])
        if e!=.None || len(size)!=4 {return 0,false}
        copy(buffer[:],size)
        return int(transmute(u32le)buffer),true
    }
    return int(location.stored),true
}

// Appends a chunk whose bytes its caller checked against address, unless it
// is stored, into the batch; commit makes it visible to other values. plain:
// the bytes are kept as they are, as the store they came from kept them
// after trying to encode them, so the try is not made twice.
chunk_put :: proc(s:^Store,address:Hash,bytes:[]u8,now:Maybe(time.Time)=nil,plain:=false) -> Error {
    if s==nil || s.state==nil || len(bytes)==0 || len(bytes)>CHUNK_MAX {return .Invalid_Argument}
    at:=(now.? or_else time.now())._nsec
    batch_enter(s) or_return
    defer batch_leave(s)
    st:=stage_take(s) or_return
    defer stage_give(s,st)
    p:=Put{s=s,stage=st,now=at,plain=plain}
    put_chunk(&p,address,bytes) or_return
    stage_write(s,st,at) or_return
    return batch_check(s,at)
}

// Appends a chunk that came as a frame of codec (a peer's), kept as it came,
// as receive_chunk does: raw holds the decoded chunk.
chunk_put_frame :: proc(s:^Store,address:Hash,codec:u8,stored,raw:[]u8,now:Maybe(time.Time)=nil) -> Error {
    if codec==CODEC_NONE {return .Invalid_Argument}
    r:=receive_begin(s,now) or_return
    error:=receive_chunk(&r,address,codec,stored,raw)
    if e:=receive_end(&r);error==.None {error=e}
    return error
}

// Chunks that came from a peer, gathered into few writes of the pack rather
// than one each. Used by one thread at a time, from receive_begin to
// receive_end.
Receive :: struct {
    put:Put,
}

receive_begin :: proc(s:^Store,now:Maybe(time.Time)=nil) -> (r:Receive,error:Error) {
    if s==nil || s.state==nil {return {},.Invalid_Argument}
    batch_enter(s) or_return
    st,e:=stage_take(s)
    if e!=.None {
        batch_leave(s)
        return {},e
    }
    return {put={s=s,stage=st,now=(now.? or_else time.now())._nsec}},.None
}

// Adds a chunk that came as a frame of codec, kept as it came (CODEC_NONE:
// as its sender's store kept it after trying to encode it, so the try is not
// made twice): stored is decoded into all of raw, the chunk's size, and
// checked against address first, so a frame of other bytes is Corrupt and
// nothing of it is kept.
receive_chunk :: proc(r:^Receive,address:Hash,codec:u8,stored,raw:[]u8) -> Error {
    p:=&r.put
    if p.stage==nil || !sizes_valid(codec,u32(len(stored)),u32(len(raw))) {return .Invalid_Argument}
    bytes:=stored
    if codec!=CODEC_NONE {
        chunk_decode(p.s,codec,stored,raw) or_return
        bytes=raw
    }
    if address_of_bytes(bytes)!=address {return .Corrupt}
    p.codec,p.stored,p.plain=codec,stored,codec==CODEC_NONE
    return put_chunk(p,address,bytes)
}

// Writes what the receive holds into the batch; commit makes it visible to
// other values.
receive_end :: proc(r:^Receive) -> Error {
    p:=&r.put
    if p.stage==nil {return .None}
    s:=p.s
    error:=stage_write(s,p.stage,p.now)
    stage_give(s,p.stage)
    if error==.None {error=batch_check(s,p.now)}
    batch_leave(s)
    p.stage=nil
    return error
}

// Checks the stored copy of a chunk against its address, as a receiver's
// report asks: a damaged copy gets a Tombstone frame, committed, so it is no
// longer read or served (Corrupt).
chunk_check :: proc(s:^Store,address:Hash,now:Maybe(time.Time)=nil) -> Error {
    if s==nil || s.state==nil {return .Invalid_Argument}
    at:=(now.? or_else time.now())._nsec
    batch_enter(s) or_return
    defer batch_leave(s)
    st:=stage_take(s) or_return
    defer stage_give(s,st)
    {
        sync.mutex_lock(&s.state.lock)
        defer sync.mutex_unlock(&s.state.lock)
        pack,location,found:=find_locked(s,address)
        if !found {return .Missing}
        buffer,e:=make([]u8,CHUNK_MAX,context.temp_allocator)
        if e!=nil {return .Out_Of_Memory}
        defer delete(buffer,context.temp_allocator)
        _,holds,read_error:=location_holds_locked(s,pack,location,address,buffer)
        if read_error==.Out_Of_Memory {return read_error}
        if read_error==.None && holds {return .None}
        tomb_stage(s,st,pack,location,address) or_return
    }
    stage_write(s,st,at) or_return
    commit(s,time.Time{_nsec=at}) or_return
    return .Corrupt
}

// The bytes of the chunk at address: a slice of its mapped pack once the pack
// is sealed and its frame holds them as they are, otherwise read or decoded
// into buffer, which holds at least CHUNK_MAX bytes or the chunk's size.
// Nothing is checked against the address: a scrub and a receiver's report find
// damage; a frame that does not decode is Corrupt.
chunk_read :: proc(s:^Store,address:Hash,buffer:[]u8) -> (bytes:[]u8,error:Error) {
    if s==nil || s.state==nil {return nil,.Invalid_Argument}
    stored,location,c:=chunk_locate(s,address,buffer,false) or_return
    if location.codec==CODEC_NONE {return stored,.None}
    if location.codec==CODEC_LENT {
        if len(buffer)<int(location.raw) {return nil,.Invalid_Argument}
        return buffer[:location.raw],lent_read(s,address,buffer[:location.raw])
    }
    defer coder_give(s,c)
    if len(buffer)<int(location.raw) {return nil,.Invalid_Argument}
    frame_decode(c,location.codec,stored,buffer[:location.raw]) or_return
    return buffer[:location.raw],.None
}

// Returns a chunk as stored in its frame and its decoded size.
chunk_read_frame :: proc(s:^Store,address:Hash,buffer:[]u8) -> (bytes:[]u8,codec:u8,raw:int,error:Error) {
    if s==nil || s.state==nil {return nil,0,0,.Invalid_Argument}
    stored,location,_:=chunk_locate(s,address,buffer,true) or_return
    if location.codec==CODEC_LENT {
        l:=&s.state.lender
        if l.read==nil {return nil,0,0,.Missing}
        return l.read(l.data,address,buffer)
    }
    return stored,location.codec,int(location.raw),.None
}

// The stored bytes of a chunk's frame: a slice of its pack's mapping once the
// pack is sealed, otherwise read with the lock held, since another thread may
// close the file after it, into buffer, or into the scratch of the coder it
// returns to decode an encoded frame with (unless keep_encoded), which the
// caller gives back. A sealed pack is mapped the first time it is read.
@(private)
chunk_locate :: proc(s:^Store,address:Hash,buffer:[]u8,keep_encoded:bool) -> (stored:[]u8,location:Location,c:^Coder,error:Error) {
    state:=s.state
    sync.mutex_lock(&state.lock)
    defer sync.mutex_unlock(&state.lock)
    if e:=s.read_index.? or_else Error.None;e!=.None {return nil,{},nil,e}
    defer if error!=.None && c!=nil {
        coder_give_locked(s,c)
        c=nil
    }
    for attempt in 0..<2 {
        pack,found_location,found:=find_locked(s,address,use_index=s.read_index!=nil)
        location=found_location
        if !found {return nil,{},c,.Missing}
        into:=buffer
        if location.codec!=CODEC_NONE && location.codec!=CODEC_LENT && !keep_encoded {
            if c==nil {c=coder_locked(s) or_return}
            into=c.scratch
        }
        stored,error=location_bytes_locked(s,pack,location,into)
        if error==.Missing && attempt==0 {
            // Removed by a sweep since this value read the generation.
            state.packs[pack].gone=true
            refresh_locked(s) or_return
            continue
        }
        if error!=.None {return nil,{},c,error}
        if state.packs[pack].view!=nil {state.packs[pack].lent=true}
        return stored,location,c,.None
    }
    return nil,{},c,.Missing
}

// A sequential reader can lend this to object_open until object_close.
Object_Scratch :: struct {
    root,chunk:[CHUNK_MAX]u8,
}

// An object held open to read its bytes, by its root.
Object :: struct {
    s:^Store,
    address:Hash,
    root:Node_View, // into root_bytes
    root_bytes:[]u8,
    nodes:[2][]u8,
    chunk:[]u8,
    owned:^Object_Scratch,
    turn:int,
}

object_open :: proc(s:^Store,address:Hash,scratch:^Object_Scratch=nil) -> (o:Object,error:Error) {
    if s==nil || s.state==nil {return {},.Invalid_Argument}
    o.s,o.address=s,address
    defer if error!=.None {object_close(&o)}
    buffer:=scratch
    if buffer==nil {
        e:runtime.Allocator_Error
        buffer,e=new(Object_Scratch,s.state.allocator)
        if e!=nil {return o,.Out_Of_Memory}
        o.owned=buffer
    }
    o.chunk=buffer.chunk[:]
    bytes:=chunk_read(s,address,buffer.root[:]) or_return
    o.root_bytes=buffer.root[:len(bytes)]
    if raw_data(bytes)!=raw_data(o.root_bytes) {copy(o.root_bytes,bytes)}
    o.root=node_parse(o.root_bytes) or_return
    if o.root.level>0 {
        for &b in o.nodes {
            e:runtime.Allocator_Error
            b,e=make([]u8,CHUNK_MAX,s.state.allocator)
            if e!=nil {return o,.Out_Of_Memory}
        }
        if len(o.root.groups)>1 {groups_check(&o) or_return}
    }
    return o,.None
}

// Above level 0 a root's groups cannot be checked against its entries alone:
// each group must begin on the boundary of its first leaf, so the leaves are
// walked once, their nodes only.
@(private)
groups_check :: proc(o:^Object) -> Error {
    Check :: struct {o:^Object,groups:[]Group,next:int,leaf,at:u64,buffers:[NODE_LEVEL_MAX+1][]u8}
    c:=Check{o=o,groups=o.root.groups}
    defer for b in c.buffers {delete(b,o.s.state.allocator)}
    visit :: proc(c:^Check,n:Node_View) -> Error {
        if n.level==0 {
            for e in n.entries {
                for c.next<len(c.groups) && u64(c.groups[c.next].first)==c.leaf {
                    if c.groups[c.next].offset!=c.at {return .Corrupt}
                    c.next+=1
                }
                c.leaf+=1
                c.at+=e.size
            }
            return .None
        }
        if c.buffers[n.level-1]==nil {
            b,e:=make([]u8,CHUNK_MAX,c.o.s.state.allocator)
            if e!=nil {return .Out_Of_Memory}
            c.buffers[n.level-1]=b
        }
        entries:=n.entries
        for e in entries {
            bytes:=chunk_read(c.o.s,e.address,c.buffers[n.level-1]) or_return
            child,parse_error:=node_parse(bytes)
            if parse_error!=.None || child.level!=n.level-1 || child.total!=e.size || len(child.groups)>0 || len(child.meta)>0 {return .Corrupt}
            visit(c,child) or_return
        }
        return .None
    }
    visit(&c,o.root) or_return
    for c.next<len(c.groups) {
        if u64(c.groups[c.next].first)!=c.leaf || c.groups[c.next].offset!=c.at {return .Corrupt}
        c.next+=1
    }
    return .None
}

object_close :: proc(o:^Object) {
    if o.s==nil {return}
    for b in o.nodes {delete(b,o.s.state.allocator)}
    if o.owned!=nil {free(o.owned,o.s.state.allocator)}
    o^={}
}

// The bytes of data under the object.
object_size :: proc(o:^Object) -> u64 {return o.root.total}

// The groups of the object's root and its meta, as slices of the object.
object_groups :: proc(o:^Object) -> []Group {return o.root.groups}
object_meta :: proc(o:^Object) -> []u8 {return o.root.meta}

// Fills buffer with the object's bytes from offset, descending once per leaf
// node and reading its chunks in order.
object_read :: proc(o:^Object,offset:u64,buffer:[]u8) -> Error {
    if o.s==nil {return .Invalid_Argument}
    if offset>o.root.total || u64(len(buffer))>o.root.total-offset {return .Invalid_Argument}
    done:=0
    for done<len(buffer) {
        at:=offset+u64(done)
        n:=o.root
        for n.level>0 {
            next:=-1
            for e,i in n.entries {
                if at<e.size {next=i;break}
                at-=e.size
            }
            if next<0 {return .Corrupt}
            n=object_child(o,n,n.entries[next]) or_return
        }
        start:=-1
        for e,i in n.entries {
            if at<e.size {start=i;break}
            at-=e.size
        }
        if start<0 {return .Corrupt}
        for e in n.entries[start:] {
            if done>=len(buffer) {break}
            bytes:=chunk_read(o.s,e.address,o.chunk) or_return
            if u64(len(bytes))!=e.size {return .Corrupt}
            done+=copy(buffer[done:],bytes[at:])
            at=0
        }
    }
    return .None
}

// The chunk that holds the byte at offset, which need not be here.
object_leaf :: proc(o:^Object,offset:u64) -> (Leaf,Error) {
    if o.s==nil {return {},.Invalid_Argument}
    return group_locate(object_source(o),o.address,0,offset)
}

// Fills buffer with the bytes of a group of the object from offset.
group_read :: proc(o:^Object,group:int,offset:u64,buffer:[]u8) -> Error {
    if o.s==nil || group<0 || group>=len(o.root.groups) {return .Invalid_Argument}
    start:=o.root.groups[group].offset
    end:=o.root.groups[group+1].offset if group+1<len(o.root.groups) else o.root.total
    if offset>end-start || u64(len(buffer))>end-start-offset {return .Invalid_Argument}
    return object_read(o,start+offset,buffer)
}

// The chunk that holds a group's byte offset: its bytes, a slice of the mapped
// pack when it is sealed and otherwise of the object's buffer until the next
// call, and where offset falls in it.
group_chunk :: proc(o:^Object,group:int,offset:u64) -> (bytes:[]u8,at:u64,error:Error) {
    if o.s==nil {return nil,0,.Invalid_Argument}
    leaf:=group_locate(object_source(o),o.address,group,offset) or_return
    bytes=chunk_read(o.s,leaf.address,o.chunk) or_return
    if u64(len(bytes))!=leaf.size {return nil,0,.Corrupt}
    start:=o.root.groups[group].offset
    return bytes,start+offset-leaf.offset,.None
}

@(private)
object_source :: proc(o:^Object) -> Node_Source {
    return {procedure=proc(data:rawptr,address:Hash) -> ([]u8,Error) {
        o:=(^Object)(data)
        if address==o.address {return o.root_bytes,.None}
        o.turn=1-o.turn
        return chunk_read(o.s,address,o.nodes[o.turn])
    },data=o}
}

@(private)
object_child :: proc(o:^Object,parent:Node_View,entry:Entry) -> (Node_View,Error) {
    return node_child(object_source(o),parent,entry)
}
