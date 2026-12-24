package mirai_net

import "core:mem"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:transport"

@(private) CREATE_MEMBERS :: 128

// One staged snapshot per connection. The reliable message number names it
// even if the previous snapshot was cancelled without a commit.
@(private)
Create_Bundle :: struct {
    id:u32,
    members:[CREATE_MEMBERS]u32,
    count,bytes:int,
    flight:bool,
}

@(private)
create_write :: proc(h:^Host,p:^Peer,w:^serial.Bit_Writer,o:int,keep:bool) {
    r:=&h.back.repl
    type:=&r.protocol.types[r.type[o]]
    words:=pool_words(&r.states,o)
    mask:=r.nonzero[o]&(peer_owns(h,p,o)?type.owner:type.others)
    var_write(w,r.generation[o],GENERATION_WIDTHS)
    kinds_write(w,r,type)
    serial.bit_write(w,u64(peer_role(h,p,o)),2)
    serial.bit_write(w,u64(r.simulation[o]),2)
    var_write(w,r.epoch[o],GENERATION_WIDTHS)
    var_write(w,p.repl.revision[o],GENERATION_WIDTHS)
    serial.bit_write_bool(w,keep)
    mask_write(w,type,mask)
    state_write(w,type,mask,words,nil)
}

@(private)
create_read :: proc(h:^Host,p:^Peer,rd:^serial.Bit_Reader,o:int,bundled:bool,tick:u32) -> Disconnect_Reason {
    r:=&h.back.repl
    pr:=&p.repl
    handle:=peer_handle(h,p)
    generation:=var_read(rd,GENERATION_WIDTHS)
    index,known:=kinds_read(rd,r)
    role:=Role(serial.bit_read(rd,2))
    simulation:=serial.bit_read(rd,2)
    epoch:=var_read(rd,GENERATION_WIDTHS)
    revision:=var_read(rd,GENERATION_WIDTHS)
    keep:=serial.bit_read_bool(rd)
    if rd.error || !known || simulation>u64(max(Simulation)) || generation==0 || role==.None {return .Protocol_Error}
    type:=&r.protocol.types[index]
    mask,valid:=mask_read(rd,type)
    if !valid || (!bundled && type.large) || (bundled && keep) {return .Protocol_Error}
    scratch:=r.words[:type.words]
    mem.zero_slice(scratch)
    if !state_read(rd,type,mask,scratch,nil) {return .Protocol_Error}
    // The creation of a replica this end has, again: its object goes on, of this type from now on.
    retyped:=r.live[o]==1 && r.generation[o]==generation
    if retyped {
        pool_free(&r.states,o);pool_free(&r.bases,o*2);pool_free(&r.bases,o*2+1)
        pr.dirty[o]=0
        bitset_clear(pr.work,o)
    } else if r.live[o]!=0 {
        replica_remove(h,p,o,true)
    }
    stored:=pool_alloc(&r.states,o,type.words) && (!keep || pool_alloc(&r.bases,o*2,type.words))
    command:=command_push(h,{kind=.Object_Created,type=Type_Id(index),role=role,simulation=Simulation(simulation),tick=tick,
        mask=type.all,connection=handle,object=Object(base.handle_make(u32(o),generation)),retyped=retyped},nil,type.words)
    if !stored || command==nil {
        pool_free(&r.states,o);pool_free(&r.bases,o*2)
        return .Capacity
    }
    copy(pool_words(&r.states,o),scratch)
    r.live[o],r.generation[o],r.type[o]=1,generation,Type_Id(index)
    pr.revision[o]=revision
    r.role[o],r.simulation[o],r.epoch[o]=role,Simulation(simulation),epoch
    pr.link[o]=role==.Held?.Created:.None
    if keep {copy(pool_words(&r.bases,o*2),scratch)}
    copy(command.words,scratch)
    return .None
}

@(private)
parent_ready :: proc(r:^Repl,pr:^Peer_Repl,o:int) -> bool {
    parent:=r.parent[o]
    return parent==0 || parent!=ORPHAN && (pr.link[parent-1]==.Created || bitset_test(pr.done,int(parent-1)))
}

@(private)
create_inline :: proc(r:^Repl,pr:^Peer_Repl,o:int) -> bool {
    if r.protocol.types[r.type[o]].large || !parent_ready(r,pr,o) {return false}
    for child:=r.child[o];child!=0;child=r.next_child[child-1] {
        if pr.link[child-1]==.Pending_Create {return false}
    }
    return true
}

// Recheck before sending a commit. Uncommitted bytes can drain harmlessly
// through the reliable stream while the links take new snapshots.
@(private)
bundle_prepare :: proc(h:^Host,p:^Peer) {
    pr:=&p.repl
    r:=&h.back.repl
    b:=&pr.bundle
    if b.flight {return}
    if b.count>0 {
        valid:=true
        for o in b.members[:b.count] {
            if pr.flags[o]&(LINK_ROLE|LINK_RETYPE)!=0 {valid=false;break}
            if r.live[o]==2 && r.simulation[o]==.Each && !pr.held && !scope_lacks(r,pr,int(o)) {continue}
            if r.live[o]!=1 || !bitset_test(pr.scope,int(o)) {valid=false;break}
        }
        if valid {return}
        for o in b.members[:b.count] {
            r.watchers[int(o)*r.peer_words+int(p.index)>>6]&~=1<<(p.index&63)
            pr.link[o],pr.dirty[o]=.Pending_Create,0
            pr.flags[o]&=LINK_REPLACE
            bitset_set(pr.work,int(o))
            link_sync(h,p,int(o))
        }
        b.count=0
    }
    c:=&p.channels[CHANNEL_CREATES]
    if transport.stream_unacknowledged(&h.back.endpoint,c.send)>0 {return}
    w:serial.Bit_Writer
    serial.bit_writer_init(&w,r.create_buffer[:c.max_message])
    serial.bit_write(&w,u64(h.back.tick),32)
    serial.bit_write(&w,0,8) // count, patched after the last complete member
    families: for word,i in pr.work {
        for rest:=word;rest!=0;rest&=rest-1 {
            root:=i*64+bitset_first(rest)
            if pr.link[root]!=.Pending_Create || !parent_ready(r,pr,root) || create_inline(r,pr,root) {continue}
            // Only a written prefix enters Staging. Its children can follow after the commit.
            b.members[b.count]=u32(root)
            queued:=b.count+1
            for b.count<queued {
                o:=b.members[b.count]
                mark:=w
                serial.bit_write(&w,u64(o),r.index_bits)
                create_write(h,p,&w,int(o),false)
                if w.overflow {w=mark;break families}
                b.count+=1
                object_bits_add(r,int(o),u64(w.bits-mark.bits))
                r.type_stats[r.type[o]].creates+=1
                pr.link[o],pr.dirty[o],pr.accum[o]=.Staging,0,0
                pr.flags[o]&=LINK_REPLACE
                bitset_clear(pr.work,int(o))
                r.watchers[int(o)*r.peer_words+int(p.index)>>6]|=1<<(p.index&63)
                if b.count==CREATE_MEMBERS {break families}
                for child:=r.child[o];child!=0 && queued<CREATE_MEMBERS;child=r.next_child[child-1] {
                    if pr.link[child-1]!=.Pending_Create {continue}
                    b.members[queued]=child-1
                    queued+=1
                }
            }
        }
    }
    if b.count==0 {return}
    data:=serial.bit_writer_flush(&w)
    data[4]=u8(b.count)
    channel_queue(h,p,CHANNEL_CREATES,data)
    b.id+=1
    p.stats.objects_sent+=u64(b.count)
    p.stats.object_bytes_sent+=u64(len(data))
}

// The marker is ordered with ordinary updates and destroys. An ack loss
// repeats just the marker, never the snapshot or its commands.
@(private)
bundle_commit_write :: proc(h:^Host,p:^Peer,w:^serial.Bit_Writer,seq:u16) -> bool {
    pr:=&p.repl
    b:=&pr.bundle
    index_bits:=h.back.repl.index_bits
    if b.count==0 || b.flight || transport.stream_unacknowledged(&h.back.endpoint,p.channels[CHANNEL_CREATES].send)>0 {return false}
    if serial.bit_writer_remaining(w)<SECTION_RESERVE+index_bits+35 || !record_push(p,{kind=.Bundle}) {return false}
    serial.bit_write_bool(w,true)
    serial.bit_write(w,u64(b.members[0]),index_bits)
    serial.bit_write(w,3,2)
    serial.bit_write(w,u64(b.id),32)
    b.flight=true
    for o in b.members[:b.count] {
        pr.link[o],pr.flight[o]=.Creating,seq
        pr.flags[o]|=LINK_REPLACE
    }
    return true
}

@(private)
bundle_commit_read :: proc(h:^Host,p:^Peer,rd:^serial.Bit_Reader,root:int) -> bool {
    b:=&p.repl.bundle
    id:=u32(serial.bit_read(rd,32))
    if rd.error || id!=b.id {return false}
    if b.bytes==0 {return b.count>0 && b.members[0]==u32(root)}
    c:=&p.channels[CHANNEL_CREATES]
    if c.size_read>0 {return false}
    body:serial.Bit_Reader
    serial.bit_reader_init(&body,c.assembly[:b.bytes])
    tick:=u32(serial.bit_read(&body,32))
    count:=int(serial.bit_read(&body,8))
    r:=&h.back.repl
    if count==0 || count>min(CREATE_MEMBERS,r.max) {return false}
    out:=h.back.outbox
    first,used:=out.count,out.used
    reason:=Disconnect_Reason.None
    for i in 0..<count {
        o:=int(serial.bit_read(&body,r.index_bits))
        if o>=r.max || i==0 && o!=root {reason=.Protocol_Error;break}
        for previous in b.members[:i] {
            if previous==u32(o) {reason=.Protocol_Error;break}
        }
        if reason!=.None {break}
        b.members[i]=u32(o)
        reason=create_read(h,p,&body,o,true,tick)
        if reason!=.None {break}
    }
    if reason==.None && (body.error || serial.bit_reader_remaining(&body)>=8) {reason=.Protocol_Error}
    if reason!=.None {
        out.count,out.used=first,used
        peer_drop(h,p,reason)
        return true
    }
    p.stats.objects_received+=u64(count-1)
    p.stats.object_bytes_received+=u64(b.bytes)
    b.count,b.bytes=count,0
    return true
}
