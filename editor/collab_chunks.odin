package editor

import "core:mem"
import vcs "mirai:kai"
import wire "mirai:net"
import "mirai:std/serial"
import "mirai:store"

// The chunks of the files of a session travel on CHUNK_CHANNEL, from the end
// that told of a file to one that lacks it: Get names chunks it lacks, and
// Data answers them as the sender's store keeps them (the chunks of a body of
// kai/chunks.odin), in messages of up to COLLAB_CHUNK_FILL bytes, the last of
// a Get marked, and whether some were not served. An end serves only the
// chunks of the files it told of (Collab_State.served), and keeps a chunk
// only when it is the bytes its address says.

COLLAB_CHUNK_FILL :: 256<<10
COLLAB_CHUNK_ASK :: 32        // chunks one Get names
COLLAB_CHUNK_QUEUED :: 32<<20 // bytes of Data waiting for a peer: a Get beyond them is not served
@(private) COLLAB_CHUNK_LAST :: u8(1)
@(private) COLLAB_CHUNK_LACKED :: u8(2)

@(private)
Collab_Chunk_Kind :: enum u8 {Get=1,Data}

// A peer's side of the chunks: what goes to it, and a message of it as its pieces arrive.
@(private)
Collab_Chunk_Peer :: struct {
    out:[dynamic][]u8,
    head,sent:int,
    queued:int,
    incoming:[dynamic]u8,
}

@(private)
collab_chunk_peer_free :: proc(p:^Collab_Chunk_Peer) {
    for message in p.out[p.head:] {delete(message)}
    delete(p.out)
    delete(p.incoming)
    p^={}
}

@(private)
collab_chunk_queue :: proc(p:^Collab_Chunk_Peer,bytes:[]u8) {
    own:=make([]u8,len(bytes))
    copy(own,bytes)
    append(&p.out,own)
    p.queued+=len(own)
}

// The chunks of the object at address are served from now on.
@(private)
collab_serve :: proc(s:^Session,st:^Collab_State,address:store.Hash) {
    scratch:=make([]u8,store.CHUNK_MAX,context.temp_allocator)
    out:=make([dynamic]store.Hash,context.temp_allocator)
    if st.served==nil {st.served=make(map[store.Hash]struct{})}
    vcs.object_chunks(&s.store,address,scratch,&st.served,&out)
}

// Up to len(out) chunks of the object at address the store lacks, each node
// before what is under it: what to ask for next.
@(private)
collab_lacking :: proc(s:^store.Store,address:store.Hash,out:^[dynamic]store.Hash) -> bool {
    walk :: proc(s:^store.Store,address:store.Hash,out:^[dynamic]store.Hash,depth:int) -> bool {
        if len(out)>=COLLAB_CHUNK_ASK {return true}
        if !store.chunk_here(s,address) {
            append(out,address)
            return true
        }
        if depth>store.NODE_LEVEL_MAX {return false}
        buffer:=make([]u8,store.CHUNK_MAX,context.temp_allocator)
        bytes,e:=store.chunk_read(s,address,buffer)
        if e!=.None {return false}
        n,pe:=store.node_parse(bytes)
        if pe!=.None {return false}
        for entry in n.entries {
            if n.level==0 {
                if !store.chunk_here(s,entry.address) && len(out)<COLLAB_CHUNK_ASK {append(out,entry.address)}
                continue
            }
            if !walk(s,entry.address,out,depth+1) {return false}
        }
        return true
    }
    return walk(s,address,out,0)
}

// Asks peer for chunks, under id.
@(private)
collab_chunk_get :: proc(peer:^Collab_Peer,id:u32,addresses:[]store.Hash) {
    w:serial.Writer
    serial.writer_init(&w,8+len(addresses)*size_of(store.Hash),context.temp_allocator)
    serial.write_scalar(&w,u8(Collab_Chunk_Kind.Get))
    serial.write_scalar(&w,id)
    serial.write_scalar(&w,u16(len(addresses)))
    serial.write_bytes(&w,mem.slice_data_cast([]u8,addresses))
    collab_chunk_queue(&peer.chunks,serial.writer_bytes(&w))
}

// A message on CHUNK_CHANNEL, whole once its last piece came. One that is
// not what it says ends the peer.
@(private)
collab_chunk_message :: proc(s:^Session,st:^Collab_State,from:int,command:wire.Command) {
    peer:=&st.peers[max(from,0)]
    p:=&peer.chunks
    data:=command.data
    if len(p.incoming)>0 || command.more {
        if len(p.incoming)+len(data)>COLLAB_CHUNK_FILL+64<<10 {
            collab_chunk_refuse(st,from,"the host sent chunks larger than a session carries")
            return
        }
        append(&p.incoming,..data)
        if command.more {return}
        data=p.incoming[:]
    }
    defer clear(&p.incoming)
    if !collab_chunk_take(s,st,from,data) {collab_chunk_refuse(st,from,"the host sent chunks that are not what their addresses say")}
}

@(private)
collab_chunk_refuse :: proc(st:^Collab_State,from:int,why:string) {
    if st.role==.Guest {
        collab_end(st,why)
        return
    }
    peer:=&st.peers[from]
    collab_disconnect(st,peer.connection,.Protocol_Error)
    collab_peer_free(peer)
    collab_roster_send(st)
}

@(private)
collab_chunk_take :: proc(s:^Session,st:^Collab_State,from:int,data:[]u8) -> bool {
    if len(data)<5 {return false}
    r:=vcs.Reader{data=data}
    kind:=vcs.read_value(&r,u8)
    id:=vcs.read_value(&r,u32le)
    peer:=&st.peers[max(from,0)]
    switch Collab_Chunk_Kind(kind) {
    case .Get:
        count:=int(vcs.read_value(&r,u16le))
        bytes:=vcs.read_bytes(&r,count*size_of(store.Hash))
        if r.short || r.at!=len(data) || count>COLLAB_CHUNK_ASK {return false}
        collab_chunk_serve(s,st,peer,u32(id),mem.slice_data_cast([]store.Hash,bytes))
        return true
    case .Data:
        flags:=vcs.read_value(&r,u8)
        if r.short {return false}
        for &f in st.fetches {
            if !f.asking || f.id!=u32(id) || f.from!=max(from,0) || !collab_fetch_active(st,&f) {continue}
            raw:=make([]u8,store.CHUNK_MAX,context.temp_allocator)
            if _,_,e:=vcs.chunks_take(&s.store,&r,raw);e!=.None {return e!=.Corrupt}
            if flags&COLLAB_CHUNK_LAST!=0 {f.asking=false}
            if flags&COLLAB_CHUNK_LACKED!=0 {f.lacked=true}
            return true
        }
        // The file may already have been superseded, or the sender revoked.
        return vcs.chunks_skip(&r)
    }
    return false
}

// Answers a Get with the chunks this end serves, as its store keeps them.
@(private)
collab_chunk_serve :: proc(s:^Session,st:^Collab_State,peer:^Collab_Peer,id:u32,addresses:[]store.Hash) {
    buffer:=make([]u8,store.CHUNK_MAX,context.temp_allocator)
    w:serial.Writer
    count:=0
    flags:=u8(0)
    begin :: proc(w:^serial.Writer,id:u32) {
        serial.writer_init(w,COLLAB_CHUNK_FILL+vcs.CHUNK_HEAD+store.CHUNK_MAX,context.temp_allocator)
        serial.write_scalar(w,u8(Collab_Chunk_Kind.Data))
        serial.write_scalar(w,id)
        serial.write_scalar(w,u8(0))
        serial.write_scalar(w,u16(0))
    }
    end :: proc(peer:^Collab_Peer,w:^serial.Writer,count:int,flags:u8) {
        bytes:=serial.writer_bytes(w)
        bytes[5]=flags
        bytes[6],bytes[7]=u8(count),u8(count>>8)
        collab_chunk_queue(&peer.chunks,bytes)
    }
    begin(&w,id)
    for address in addresses {
        _,served:=st.served[address]
        if !served || peer.chunks.queued>COLLAB_CHUNK_QUEUED {
            flags|=COLLAB_CHUNK_LACKED
            continue
        }
        stored,codec,raw,e:=store.chunk_read_frame(&s.store,address,buffer)
        if e!=.None {
            flags|=COLLAB_CHUNK_LACKED
            continue
        }
        if w.count+vcs.CHUNK_HEAD+len(stored)>COLLAB_CHUNK_FILL && count>0 {
            end(peer,&w,count,0)
            begin(&w,id)
            count=0
        }
        a:=address
        serial.write_bytes(&w,a[:])
        serial.write_scalar(&w,codec)
        serial.write_scalar(&w,u32(raw))
        serial.write_scalar(&w,u32(len(stored)))
        serial.write_bytes(&w,stored)
        count+=1
    }
    end(peer,&w,count,flags|COLLAB_CHUNK_LAST)
}

// Each update: what waits for each peer goes as its channel takes it.
@(private)
collab_chunks_update :: proc(s:^Session,st:^Collab_State) {
    for &peer in st.peers {
        if !peer.used || peer.connection==0 && st.role==.Host {continue}
        p:=&peer.chunks
        for p.head<len(p.out) {
            message:=p.out[p.head]
            if collab_send(st,peer.connection,CHUNK_CHANNEL,message,&p.sent)!=.None || p.sent<len(message) {break}
            p.queued-=len(message)
            delete(message)
            p.head+=1
            p.sent=0
        }
        if p.head>0 && p.head==len(p.out) {
            clear(&p.out)
            p.head=0
        }
    }
}
