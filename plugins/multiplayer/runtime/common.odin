package multiplayer

import "core:math/linalg"
import "core:mem"
import "mirai:core"
import input "mirai:engine/input"
import "mirai:engine/render"
import wire "mirai:net"
import "mirai:std/base"

// What both ends do with the world: read and write the replicated components
// by reflection, move a replica, send events.

@(private)
row_stamp :: proc(table:^core.Raw_Table,e:core.Entity) -> u64 {
    if table==nil {return 0}
    row:=core.raw_row(table,e)
    return row<0?0:table.stamps[row]
}

@(private)
row_changed :: proc(table:^core.Raw_Table,e:core.Entity,stamp,layout:^u64) -> bool {
    if table==nil {return false}
    now:=row_stamp(table,e)
    changed:=now!=stamp^ || table.layout!=layout^
    stamp^,layout^=now,table.layout
    return changed
}

// The fragments an entity replicates: its pose, its motion when a simulation
// moves it, its driver when it has a Move_Input, and its replicated
// components, on or off; with listed, also what that type lists. False when
// they do not fit an object.
@(private)
entity_kinds :: proc(s:^Net_Session,w:core.World_Ref,e:core.Entity,kinds:^[wire.MAX_FRAGMENTS]wire.Fragment_Id,listed:^Net_Type=nil) -> (count:int,fits:bool) {
    kinds[0]=FRAGMENT_POSE
    count=1
    if core.staged(core.world_table_of(w,core.Motion),e)!=nil || listed!=nil && listed.motion>=0 {
        kinds[count]=FRAGMENT_MOTION
        count+=1
    }
    if moves:=core.world_table_of(w,input.Move_Input);moves!=nil && core.staged(moves,e)!=nil || listed!=nil && listed.driver>=0 {
        kinds[count]=FRAGMENT_DRIVER
        count+=1
    }
    components:=0
    for kind,table in s.fragments {
        if kind==wire.FRAGMENT_NONE {continue}
        info:=&w.info.tables[table]
        if core.raw_staged(core.world_table_at(w,info),info.info,e)==nil && (listed==nil || !type_has(listed,table)) {continue}
        if components==COMPONENTS {return count,false}
        kinds[count]=kind
        count+=1
        components+=1
    }
    return count,true
}

// The tables the network reads and writes for each replica, resolved once
// for a pass over them: never kept in the session, for a copy of the world or
// a scene that replaces it has its own.
@(private)
Net_Tables :: struct {
    parents:^core.Table(core.Parent),
    transforms:^core.Table(core.Transform),
    motions:^core.Table(core.Motion),
    moves:^core.Table(input.Move_Input),
    replicas:^core.Table(core.Pose_Target),
    hidden:^core.Table(render.Hidden),
    bounds:^core.Table(Replicate_Bounds),
}

@(private)
net_tables :: proc(w:core.World_Ref) -> Net_Tables {
    return {core.world_table_of(w,core.Parent),core.world_table_of(w,core.Transform),core.world_table_of(w,core.Motion),core.world_table_of(w,input.Move_Input),core.world_table_of(w,core.Pose_Target),core.world_table_of(w,render.Hidden),core.world_table_of(w,Replicate_Bounds)}
}

// The radius of an entity on the network: what its Replicate says, or that of what it collides with.
@(private)
replicate_radius :: proc(n:Net_Tables,e:core.Entity,config:Replicate) -> f32 {
    if config.radius!=0 || n.bounds==nil {return config.radius if config.radius!=0 else RADIUS_UNKNOWN}
    bounds,known:=core.get(n.bounds,e)
    return bounds.radius if known else RADIUS_UNKNOWN
}

// The velocities of what a simulation moves, as this end has them now.
@(private)
motion_read :: proc(n:Net_Tables,e:core.Entity) -> (motion:Motion_State,awake:bool) {
    held:=core.staged(n.motions,e)
    if held==nil {return}
    return {held.linear,held.angular},held.awake
}

// The fields of the components of a type that mask names, from the state a
// command carries into the entity; a component it lacks is added whole, also
// when the pose changed (it came back), and one the pose says the entity
// lacks (Pose.absent) goes. One that names an entity this end does not have,
// not here yet or not replicated, leaves the entity until it does: it would
// name something else. But one whose own copy names there what no object is
// (references_kept) stays, and takes the rest of its fields.
@(private)
components_apply :: proc(s:^Net_Session,w:core.World_Ref,e:core.Entity,t:^Net_Type,command:^wire.Command,mask:u64) {
    pending:=t.references!=0?wire.object_references_pending(&s.host,command):0
    pose:Pose
    wire.object_read(&s.host,command,0,&pose,max(u64))
    posed:=mask&wire.type_fragment_mask(&s.protocol,t.type,0)!=0
    for k in 0..<t.count {
        fragment:=t.first+k
        bits:=wire.type_fragment_mask(&s.protocol,t.type,fragment)
        info:=&w.info.tables[t.tables[k]]
        table:=core.world_table_at(w,info)
        if !posed && mask&bits==0 {continue}
        row:=core.raw_staged(table,info.info,e)
        if pose.absent&(wire.Fragment_Mask(1)<<uint(k))!=0 {
            if row!=nil {core.raw_remove(table,e)}
            continue
        }
        if mask&bits==0 && (row!=nil || !posed) {continue}
        if pending&bits!=0 {
            if row!=nil && references_kept(s,w,command,fragment,row,pending) {
                wire.object_read(&s.host,command,fragment,row,mask&~pending)
            } else if row!=nil {core.raw_remove(table,e)}
            continue
        }
        if row!=nil {
            wire.object_read(&s.host,command,fragment,row,mask)
            continue
        }
        value:=s.scratch[:info.info.size]
        if info.default!=nil {info.default(raw_data(value))} else {mem.zero_slice(value)}
        wire.object_read(&s.host,command,fragment,raw_data(value),max(u64))
        core.raw_add(table,info.info,e,raw_data(value))
    }
}

// Disabled entities keep their own visibility while their rows are off.
@(private)
pose_hidden :: proc "contextless" (n:Net_Tables,e:core.Entity) -> bool {
    if n.hidden==nil {return false}
    _,off,found:=core.raw_state(core.raw(n.hidden),e)
    return found && !off
}

@(private)
pose_visibility :: proc(hidden:^core.Table(render.Hidden),e:core.Entity,hide:bool) {
    if hidden==nil {return}
    // A pending change or a disabled entity can hide the row from set_hidden.
    if row_staged(core.raw(hidden),e)==hide {
        if hide {
            if _,off,_:=core.raw_state(core.raw(hidden),e);off {core.enable(hidden,e)}
        }
        return
    }
    if core.has(hidden,e)!=hide {render.set_hidden(hidden,e,hide);return}
    if hide {core.add(hidden,e,render.Hidden{})} else {core.remove(hidden,e)}
}

// An ancestor can govern scope through a non-replicated parent. Only the direct
// parent defines the frame of the local transform.
@(private)
pose_frame :: proc(s:^Net_Session,n:Net_Tables,e:core.Entity) -> core.Entity {
    parent,found:=core.get(n.parents,e)
    if !found || wire.object_of_user(&s.host,u64(parent.entity))==0 {return core.NONE}
    return parent.entity
}

// Section and prefab parents that have no network object belong to the scene.
@(private)
pose_parent :: proc(s:^Net_Session,n:Net_Tables,e,parent:core.Entity) {
    if n.parents==nil || parent==e {return}
    old,found:=core.peek(n.parents,e)
    if old.entity==parent {return}
    if parent!=core.NONE {
        old.entity=parent
        core.add(n.parents,e,old)
    } else if found && wire.object_of_user(&s.host,u64(old.entity))!=0 {
        core.remove(n.parents,e)
    }
}

// Puts an entity where a state of the network says, with those velocities:
// whoever owns its Transform takes it at the start of the next tick
// (core.Pose_Target). rest also puts a body to sleep there.
@(private)
pose_apply :: proc(s:^Net_Session,w:core.World_Ref,n:Net_Tables,e:core.Entity,t:^Net_Type,pose:Pose,motion:Motion_State,follow:bool,rest:=false) {
    pose_parent(s,n,e,pose.parent)
    components_turn(w,e,t,pose.off)
    s.placed+=1
    replica_write(n,e,{
        follow=follow,placed=s.placed,rest=rest,position=pose.position,rotation=pose.rotation,scale=pose.scale,
        linear=motion.linear,angular=motion.angular,
    })
}

// A shown replica heads for a state of the network in the tick, pushing what
// it touches; one farther than it goes in a tick is put there first.
@(private)
pose_follow :: proc(s:^Net_Session,w:core.World_Ref,n:Net_Tables,e:core.Entity,t:^Net_Type,pose:Pose,motion:Motion_State,behind:u16,jumped:=false) {
    pose_parent(s,n,e,pose.parent)
    components_turn(w,e,t,pose.off)
    value:=core.Pose_Target{
        follow=true,behind=behind,position=pose.position,rotation=pose.rotation,scale=pose.scale,
        linear=motion.linear,angular=motion.angular,
    }
    held:=core.staged(n.replicas,e)
    local,has:=core.get(n.transforms,e)
    if !jumped && held!=nil && has && linalg.length2(local.position-pose.position)<=wire.SNAP_DISTANCE*wire.SNAP_DISTANCE {
        value.placed=held.placed
    } else {
        s.placed+=1
        value.placed=s.placed
    }
    if held!=nil {held^=value} else {core.add(n.replicas,e,value)}
}

@(private)
replica_write :: proc(n:Net_Tables,e:core.Entity,value:core.Pose_Target) {
    if held:=core.staged(n.replicas,e);held!=nil {held^=value} else {core.add(n.replicas,e,value)}
}

// The components of a type that the entity turned off by themselves, and
// those it lacks, a bit each (Pose.off, Pose.absent).
@(private)
components_off :: proc(w:core.World_Ref,e:core.Entity,t:^Net_Type) -> (off,absent:wire.Fragment_Mask) {
    for k in 0..<t.count {
        info:=&w.info.tables[t.tables[k]]
        _,turned,found:=core.raw_state(core.world_table_at(w,info),e)
        if !found {absent|=1<<uint(k)}
        // Which one of a single component is on is of each end: a sky active here, another there.
        if turned && !info.single {off|=1<<uint(k)}
    }
    return
}

// Turns the components of a type off or on as the bits of a state say.
@(private)
components_turn :: proc(w:core.World_Ref,e:core.Entity,t:^Net_Type,mask:wire.Fragment_Mask) {
    for k in 0..<t.count {
        info:=&w.info.tables[t.tables[k]]
        if info.single {continue}
        table:=core.world_table_at(w,info)
        _,off,found:=core.raw_state(table,e)
        want:=mask&(wire.Fragment_Mask(1)<<uint(k))!=0
        // A row that waits for the end of the function turns after it is added.
        waits:=!found && core.raw_added(table,info.info,e)!=nil
        if !waits && (!found || off==want) {continue}
        if want {core.raw_disable(table,e)} else {core.raw_enable(table,e)}
    }
}

@(private)
driver_read :: proc(n:Net_Tables,e:core.Entity) -> (value:Driver_State) {
    if n.moves!=nil {value.move,value.has_move=core.get(n.moves,e)}
    return
}

// A connection batches messages by type until the tick takes them.
Pending_Messages :: struct {blocks:[dynamic]u128,count,size:int}

// The messages that arrived go to the World, which hands them to its next tick. Those of a
// message with PENDING_EVENTS waiting there stay for the one after.
@(private)
messages_take :: proc(s:^Net_Session,pending:^Net_Pending) {
    for &arrived,event in s.received {
        if arrived.count==0 {continue}
        waiting:=arrived.count
        for run in pending.runs {if run.event==event {waiting+=run.count}}
        if waiting>PENDING_EVENTS {continue}
        at:=len(pending.bytes)
        _,no_bytes:=append(&pending.bytes,..mem.slice_to_bytes(arrived.blocks[:])[:arrived.size])
        _,no_run:=append(&pending.runs,Pending_Run{event,arrived.count,at,arrived.size})
        if no_bytes!=nil || no_run!=nil {
            base.truncate(&pending.bytes,at)
            messages_lost(s)
        }
        arrived.count=0
    }
}

@(private)
messages_lost :: proc(s:^Net_Session) {
    core.report(s.problems,core.NONE,"net.memory","the messages that arrived were dropped: out of memory to hand them to the tick; free memory")
}

// Hands a tick its messages. again: it runs again, with those its World went back to.
@(private)
messages_fill :: proc(s:^Net_Session,pending:^Net_Pending,m:^core.Net_Messages,again:=false) {
    clear(&m.types);clear(&m.blocks)
    if !again {
        messages_take(s,pending)
        parts_clear(&s.parts)
        s.parts,s.parts_next=s.parts_next,s.parts
    }
    defer {clear(&pending.runs);clear(&pending.bytes)}
    // Those of each message start at a block.
    if resize(&m.types,len(s.received))!=nil || resize(&m.blocks,len(pending.bytes)/size_of(u128)+len(s.received))!=nil {
        clear(&m.types);clear(&m.blocks)
        messages_lost(s)
        return
    }
    first:=0
    for &type,event in m.types {
        type={first,0}
        out,used:=mem.slice_to_bytes(m.blocks[first:]),0
        for run in pending.runs {
            if run.event!=event {continue}
            used+=copy(out[used:],pending.bytes[run.at:][:run.size])
            type.count+=run.count
        }
        first+=(used+size_of(u128)-1)/size_of(u128)
    }
    base.truncate(&m.blocks,first)
}

// A message a client holds: of the server's tick it was sent in, about
// object or none, its record at held_bytes[at:].
@(private)
Held_Message :: struct {
    event:int,
    object:Object,
    tick:u32,
    whole:u32, // the tick of the first whole state of its replica since tick; 0 until it came
    at:int,
}

// Client, before the messages go to the tick: those that are due go, in the
// order they came. One about a replica is due once the replica has the whole
// state of the server from the tick it was sent in or later, which the server
// sends after the message, and, interpolated, shows it; one about none, one
// this client simulates or one whose replica is gone, at once.
@(private)
messages_release :: proc(s:^Net_Session) {
    kept,bytes:=0,0
    for &held in s.held {
        event:=s.events[held.event]
        sender,stride:=core.message_layout(event.size,event.align)
        record:=s.held_bytes[held.at:][:stride]
        r:=replica_of(s,held.object)
        if r!=nil && held.whole==0 && i32(r.complete-held.tick)>=0 {held.whole=r.complete}
        if r==nil || r.waits || r.mode==.Here || held.whole!=0 && (r.mode!=.Interpolated || r.shown_set && i32(r.shown-held.whole)>=0) {
            if held.object!=0 {(^core.Entity)(&record[sender+8])^=core.Entity(wire.object_user(&s.host,held.object))}
            message_push(s,held.event,record)
            continue
        }
        copy(s.held_bytes[bytes:],record)
        s.held[kept]=held
        s.held[kept].at=bytes
        kept+=1
        bytes+=stride
    }
    base.truncate(&s.held,kept)
    base.truncate(&s.held_bytes,bytes)
}

@(private)
messages_init :: proc(s:^Net_Session,w:core.World_Ref) -> bool {
    if s.received!=nil {return true}
    s.info=w.info
    if s.allocator.procedure==nil {s.allocator=context.allocator}
    pending,err:=make([]Pending_Messages,len(w.info.messages),s.allocator)
    if err!=nil {return false}
    s.received=pending
    for &entry in pending {entry.blocks.allocator=s.allocator}
    return true
}

// A message for the next tick, after those of its type that came before.
@(private)
message_push :: proc(s:^Net_Session,event:int,record:[]u8) {
    copy(message_reserve(s,event,len(record)),record)
}

@(private)
message_reserve :: proc(s:^Net_Session,event,stride:int) -> []u8 {
    pending:=&s.received[event]
    if pending.count>=PENDING_EVENTS {
        s.stats.events_dropped+=1
        core.report(s.problems,core.NONE,"net.events_pending","a message of type %v was dropped: %d of its type wait for the next tick of this world, which runs none (it is paused); resume it, or have the other ends send less while it is paused",s.info.messages[event].type,PENDING_EVENTS)
        return nil
    }
    used:=pending.count*stride
    if resize(&pending.blocks,(used+stride+15)/16)!=nil {
        s.stats.events_dropped+=1
        core.report(s.problems,core.NONE,"net.memory","a message of type %v was dropped: out of memory to keep it until the next tick; free memory",s.info.messages[event].type)
        return nil
    }
    pending.count+=1
    pending.size=used+stride
    return ([^]u8)(raw_data(pending.blocks))[used:][:stride]
}

// Whether what this end sends reaches itself: it is alone, or the server.
@(private)
sends_itself :: proc "contextless" (s:^Net_Session) -> bool {return !s.host_ready || s.mode==.Server}

// Local messages share the remote inbox limit and ordering. again: of a tick that runs again,
// whose others the network carried the first time.
@(private)
local_messages :: proc(s:^Net_Session,w:core.World_Ref,outbox:^Net_Outbox,pending:^Net_Pending,again:bool) {
    if !s.host_ready {
        for part in outbox.parts {delete(part.bytes)}
        clear(&outbox.parts)
    }
    kept:=0
    for item in outbox.queue.items {
        event:=-1
        for m,i in w.info.messages {
            if m.type==item.type {event=i;break}
        }
        if event<0 || w.info.messages[event].from==.Server {
            if s.host_ready && item.to!=LOCAL_HOST && (!again || item.local_done) {
                outbox.queue.items[kept]=item
                outbox.queue.items[kept].local_done=true
                kept+=1
            }
            if event<0 || item.local_done || s.dedicated || item.to!=0 && item.to!=LOCAL_HOST {continue}
        }
        m:=w.info.messages[event]
        if m.from==.Owner && !locally_owned(w,item.about) {
            core.report(s.problems,item.about,"net.event_owner","%v needs a local seat or its body",m.type)
            continue
        }
        if !messages_init(s,w) {
            core.report(s.problems,item.about,"net.memory","no memory for local messages")
            continue
        }
        sender,stride:=core.message_layout(m.info.size,m.info.align)
        record:=message_reserve(s,event,stride)
        if record==nil {continue}
        mem.zero_slice(record)
        copy(record[:m.info.size],outbox.bytes[item.at:])
        (^core.Entity)(&record[sender+8])^=item.about
        if !again {s.stats.events_received+=1}
    }
    base.truncate(&outbox.queue.items,kept)
    if kept==0 {clear(&outbox.bytes)}
    if pending!=nil {messages_take(s,pending)}
}

@(private)
parts_clear :: proc(parts:^[dynamic]Journal_Arrived) {
    for part in parts {delete(part.bytes)}
    clear(parts)
}

// Streams the parts the journals handed. One does not start before the one
// before it to its connection is in the host whole; one the host has no room
// for waits for the next tick without holding up those to other connections.
@(private)
parts_send :: proc(s:^Net_Session,outbox:^Net_Outbox) {
    kept:=0
    for i in 0..<len(outbox.parts) {
        part:=outbox.parts[i]
        waits:=false
        for before in outbox.parts[:kept] {waits ||= before.to==part.to}
        // Invalid: its connection is gone.
        if !waits && (wire.message_send(&s.host,part.to,JOURNAL_CHANNEL,part.bytes,&part.sent)==.Invalid || part.sent==len(part.bytes)) {
            delete(part.bytes)
            continue
        }
        outbox.parts[kept]=part
        kept+=1
    }
    base.truncate(&outbox.parts,kept)
}

// Sends the messages the games queued, and the parts.
@(private)
events_send :: proc(s:^Net_Session,outbox:^Net_Outbox) {
    parts_send(s,outbox)
    h:=&s.host
    items:=outbox.queue.items[:]
    sent:=len(items)
    defer {
        remove_range(&outbox.queue.items,0,sent)
        if len(outbox.queue.items)==0 {clear(&outbox.bytes)}
    }
    for item,k in items {
        event:=-1
        for record,i in s.events {
            if record.type==item.type {event=i;break}
        }
        if event<0 {
            core.report(s.problems,core.NONE,"net.event","a message of type %v was not sent: it is not a message of the network; declare its structure @(net_message)",item.type)
            continue
        }
        if s.info.messages[event].from==.Owner && item.about==core.NONE {
            core.report(s.problems,item.about,"net.event_owner","%v needs an entity",item.type)
            continue
        }
        object:Object
        if item.about!=core.NONE {
            object=wire.object_of_user(h,u64(item.about))
            if object==0 {
                core.report(s.problems,item.about,"net.event_about","a message of type %v about this entity was not sent: the entity is not replicated; send it about an entity with Replicate, or about none",item.type)
                continue
            }
        }
        // Where its fields are aligned.
        payload:=s.scratch[:s.events[event].size]
        copy(payload,outbox.bytes[item.at:])
        error:=wire.event_send(h,wire.Event_Id(event),object,raw_data(payload),item.to)
        if error==.None {
            s.stats.events_sent+=1
        } else if error==.Full && s.events[event].reliable {
            // The queue of a connection has no room: it waits for the next
            // frame with what was asked after it, in order.
            sent=k
            return
        } else {
            core.report(s.problems,item.about,"net.event_send","a message of type %v was not sent: the host refused it (%v): its queue is full, or it does not fit in a packet; send fewer or smaller messages",item.type,error)
        }
    }
}
