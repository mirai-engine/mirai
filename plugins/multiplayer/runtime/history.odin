package multiplayer

import "core:mem"
import "core:slice"
import "mirai:core"
import input "mirai:engine/input"
import wire "mirai:net"

@(private)
Authoritative :: struct {
    object:Object,
    tick:u32,
    mask,available:u64,
    checked:bool,
    hides:bool, // Pose.hidden changed with it
}

// The states of the server kept for a predicted replica: a row of the
// history for each record slot, where the state of a tick is at its number
// modulo the history. One of a tick takes the place of the one a whole
// history older.
@(private)
authority_slot :: proc(s:^Net_Session,r:^Replica,index:int) -> (^Authoritative,[]u32) {
    at:=int(r.slot)*s.client.history+index
    return &s.client.authoritative[at],s.client.authoritative_words[at*s.client.words_per:][:s.client.words_per]
}

// A replica takes a record slot: the states another one left in its row are not its own.
@(private)
authority_clear :: proc(s:^Net_Session,r:^Replica) {
    for index in 0..<s.client.history {
        record,_:=authority_slot(s,r,index)
        record^={}
    }
}

@(private)
authoritative_capture :: proc(s:^Net_Session,r:^Replica,command:^wire.Command) {
    if r.mode!=.Predicted || r.slot<0 {return}
    record,words:=authority_slot(s,r,int(command.tick)%s.client.history)
    if record.object==r.object && record.tick==command.tick {
        record.mask|=command.mask
    } else {
        record^={object=r.object,tick=command.tick,mask=command.mask}
    }
    record.available,record.checked=r.available,false
    record.hides||=r.hides
    copy(words,command.words)
}

// The state of the server of a tick, or without exact the newest one kept
// at or before it: going back from the slot of the tick, the first state
// found at the slot of its own tick, and when there is none in a whole
// history, the nearest of the older ones left.
@(private)
authoritative_command :: proc(s:^Net_Session,r:^Replica,tick:u32,exact:bool) -> (command:wire.Command,found:bool) {
    // Only a predicted replica has a row of them: the slot of another is of the interpolation.
    if r.mode!=.Predicted || r.slot<0 {return}
    history:=s.client.history
    start:=int(tick)%history
    distance:=max(u32)
    for back in 0..<(exact?1:history) {
        record,words:=authority_slot(s,r,(start-back+history)%history)
        if record.object!=r.object || i32(tick-record.tick)<0 {continue}
        behind:=tick-record.tick
        if exact && behind!=0 || found && behind>=distance {continue}
        distance,found=behind,true
        command={kind=.Object_Updated,object=r.object,type=r.type,tick=record.tick,mask=record.available,words=words}
        if behind==u32(back) {break}
    }
    return
}

@(private)
components_mask :: proc(s:^Net_Session,t:^Net_Type) -> (mask:u64) {
    for k in 0..<t.count {mask|=wire.type_fragment_mask(&s.protocol,t.type,t.first+k)}
    return
}

// The components recorded of a predicted replica for a tick (record_of).
@(private)
record_words :: proc(s:^Net_Session,r:^Replica,tick:u32) -> []u32 {
    at:=(int(tick)%s.client.history)*s.desc.predicted_capacity+int(r.slot)
    return s.client.record_words[at*s.client.words_per:][:s.client.words_per]
}

@(private)
record_components :: proc(s:^Net_Session,w:core.World_Ref,r:^Replica,tick:u32) {
    at:=(int(tick)%s.client.history)*s.desc.predicted_capacity+int(r.slot)
    words:=record_words(s,r,tick)
    record:=&s.client.records[at]
    record.bindings=wire.object_binding_revision(&s.host)
    previous:=record_of(&s.client,&s.desc,r,tick-1) or_else nil
    if previous!=nil {
        copy(words,record_words(s,r,tick-1))
    } else {mem.zero_slice(words)}
    t:=net_type(s,r.type)
    for k in 0..<t.count {
        info:=&w.info.tables[t.tables[k]]
        table:=core.world_table_at(w,info)
        fragment:=t.first+k
        record.stamps[fragment],record.layouts[fragment]=row_stamp(table,r.entity),table.layout
        if previous!=nil && previous.stamps[fragment]==record.stamps[fragment] && previous.layouts[fragment]==record.layouts[fragment] && (t.references&(1<<wire.Fragment_Mask(fragment))==0 || previous.bindings==record.bindings) {continue}
        component_pack(s,w,r.entity,t,k,words)
    }
}

// A component of an entity in the words of its type; zeroes without it.
@(private)
component_pack :: proc(s:^Net_Session,w:core.World_Ref,e:core.Entity,t:^Net_Type,k:int,words:[]u32) {
    info,fragment:=&w.info.tables[t.tables[k]],t.first+k
    if source:=core.raw_find(core.world_table_at(w,info),info.info,e);source!=nil {
        wire.object_pack(&s.host,t.type,fragment,source,words)
        return
    }
    for leaf in s.protocol.types[t.type].leaves {
        if int(leaf.fragment)==fragment {mem.zero_slice(words[leaf.word:][:leaf.words])}
    }
}

// The change bits of the components a state of the server has as words, what
// this end had at its tick: there is nothing to take. Taken, they would put
// the present back to that tick, and lose a reference to an entity that does
// not replicate, which both ends have and no state can name.
@(private)
components_known :: proc(s:^Net_Session,t:^Net_Type,command:^wire.Command,words:[]u32) -> u64 {
    known:=components_mask(s,t)
    for leaf in s.protocol.types[t.type].leaves {
        bit:=u64(1)<<leaf.bit
        if known&bit!=0 && !slice.equal(words[leaf.word:][:leaf.words],command.words[leaf.word:][:leaf.words]) {known&~=bit}
    }
    return known
}

// Whether the replicated components a state of the server carries differ from those recorded for
// its tick: the table of the first that differs and how many quantized words differ in all. Those the
// entity lacks there (Pose.absent) keep in the state the last value they had, which says nothing.
@(private)
record_components_differ :: proc(s:^Net_Session,r:^Replica,tick:u32,command:^wire.Command,absent:wire.Fragment_Mask) -> (table,words:int,differs:bool) {
    t:=net_type(s,r.type)
    // What names nothing here yet is not taken, whatever was predicted.
    mask:=components_mask(s,t)&command.mask&~wire.object_references_pending(&s.host,command)
    for k in 0..<t.count {
        if absent&(wire.Fragment_Mask(1)<<uint(k))!=0 {mask&~=wire.type_fragment_mask(&s.protocol,t.type,t.first+k)}
    }
    if mask==0 {return}
    recorded:=record_words(s,r,tick)
    for leaf in s.protocol.types[t.type].leaves {
        if mask&u64(1<<uint(leaf.bit))==0 {continue}
        for index in int(leaf.word)..<int(leaf.word)+int(leaf.words) {
            if recorded[index]==command.words[index] {continue}
            if !differs {
                component:=int(leaf.fragment)-t.first
                table=component>=0 && component<t.count?t.tables[component]:-1
            }
            words+=1
            differs=true
        }
    }
    return
}

@(private)
authoritative_apply :: proc(s:^Net_Session,w:core.World_Ref,tick:u32,baseline:bool) {
    es:=core.world_entities(w)
    n:=net_tables(w)
    for &r in s.client.replicas[:s.client.replica_high] {
        if r.object==0 || !core.alive(es,r.entity) || r.mode!=.Predicted {continue}
        command,found:=authoritative_command(s,&r,tick,!baseline)
        if !found {continue}
        t:=net_type(s,r.type)
        pending:=wire.object_references_pending(&s.host,&command)
        if r.references&~pending!=0 {s.stats.references_resolved+=1}
        r.references=pending
        mask:=command.mask
        if pending!=0 {
            words:=sample_words(&s.client,s.client.sample)
            for k in 0..<t.count {component_pack(s,w,r.entity,t,k,words)}
            mask&~=components_known(s,t,&command,words)
        }
        components_apply(s,w,r.entity,t,&command,mask)
        if command.tick==tick || baseline && replica_known(&s.client,&r,tick) {
            pose:Pose
            motion:Motion_State
            wire.object_read(&s.host,&command,0,&pose,max(u64))
            if t.motion>=0 {wire.object_read(&s.host,&command,t.motion,&motion,max(u64))}
            pose_apply(s,w,n,r.entity,t,pose,motion,false)
            if command.tick==tick {
                if authority,_:=authority_slot(s,&r,int(tick)%s.client.history);authority.hides {pose_visibility(n.hidden,r.entity,pose.hidden)}
            }
        }
    }
    core.world_settle(w)
}

// Each sample retains its own frame, including samples ahead of the display.
@(private)
parents_refresh :: proc(s:^Net_Session,w:core.World_Ref,r:^Replica) {
    command:=replica_command(s,r)
    pose:Pose
    wire.object_read(&s.host,&command,0,&pose,max(u64))
    r.pose.parent=pose.parent
    r.parent_pending=wire.object_references_pending(&s.host,&command,0)!=0
    if r.mode==.Here {pose_parent(s,net_tables(w),r.entity,r.pose.parent)}
    if r.samples<0 {return}
    c:=&s.client
    for i in 0..<wire.interpolation_count(&c.interpolation,int(r.samples)) {
        state,tick,_:=wire.interpolation_entry(&c.interpolation,int(r.samples),i)
        sample:=(^Sample)(raw_data(state))
        command.words=sample_words(c,state)
        wire.object_read(&s.host,&command,0,&pose,max(u64))
        sample.pose.parent=pose.parent
        r.parent_pending ||= wire.object_references_pending(&s.host,&command,0)!=0
        if r.shown_set && tick==r.shown {pose_parent(s,net_tables(w),r.entity,sample.pose.parent)}
    }
}

@(private)
references_refresh :: proc(s:^Net_Session,w:core.World_Ref) {
    // The tree too: a part of an object comes with its prefab, after the object is bound.
    revision,tree:=wire.object_binding_revision(&s.host),u64(0)
    if hierarchy:=core.world_storage_of(w,core.Hierarchy);hierarchy!=nil {tree=hierarchy.version}
    if revision==s.client.bindings && tree==s.client.hierarchy {return}
    s.client.bindings,s.client.hierarchy=revision,tree
    es:=core.world_entities(w)
    for &r in s.client.replicas[:s.client.replica_high] {
        if r.object==0 || !core.alive(es,r.entity) {continue}
        if r.parent_pending {parents_refresh(s,w,&r)}
        if r.references==0 {continue}
        if r.mode==.Predicted {
            // Recheck the saved state on reconciliation. Never patch the live prediction.
            if r.slot>=0 {
                record,_:=authority_slot(s,&r,int(r.tick)%s.client.history)
                record.checked=false
            }
            continue
        }
        command:wire.Command
        if r.mode==.Interpolated {
            if !r.shown_set {continue}
            for index in 0..<wire.interpolation_count(&s.client.interpolation,int(r.samples)) {
                state,tick,_:=wire.interpolation_entry(&s.client.interpolation,int(r.samples),index)
                if tick!=r.shown {continue}
                sample:=(^Sample)(raw_data(state))
                command={kind=.Object_Updated,type=r.type,object=r.object,tick=tick,
                    mask=sample.available,words=sample_words(&s.client,state)}
                break
            }
            if command.words==nil {continue}
        } else {
            command=replica_command(s,&r)
        }
        pending:=wire.object_references_pending(&s.host,&command)
        resolved:=r.references&~pending&command.mask
        r.references=pending
        if pending!=0 {s.stats.references_deferred+=1}
        if resolved==0 {continue}
        s.stats.references_resolved+=1
        components_apply(s,w,r.entity,net_type(s,r.type),&command,resolved)
    }
    core.world_settle(w)
}

// The Move_Input of a replica another end drives, from a state of the server.
@(private)
driver_apply :: proc(s:^Net_Session,n:Net_Tables,r:^Replica,command:^wire.Command) {
    t:=net_type(s,r.type)
    moves:=n.moves
    driver:Driver_State
    if t.driver<0 || moves==nil || !wire.object_read(&s.host,command,t.driver,&driver,max(u64)) || !driver.has_move {return}
    if old,has:=core.get(moves,r.entity);!has || old!=driver.move {core.add(moves,r.entity,driver.move)}
}

// What another end drives and this client simulates runs each tick with the
// Move_Input the server had at it: the last one not later than the tick, or
// else the newest. What is interpolated takes it with its state (replica_show).
@(private)
client_inputs :: proc(s:^Net_Session,w:core.World_Ref,tick:u32) {
    es:=core.world_entities(w)
    n:=net_tables(w)
    for &r in s.client.replicas[:s.client.replica_high] {
        if r.object==0 || r.role==.Predicted || r.role==.Held || r.mode==.Interpolated || !core.alive(es,r.entity) {continue}
        t:=net_type(s,r.type)
        if t.driver<0 {continue}
        command:=replica_command(s,&r)
        if historic,found:=authoritative_command(s,&r,tick,false);found {command=historic}
        if s.client.sync_fed!=nil {
            feed(&s.client,r.object);feed(&s.client,command.tick==tick)
            for leaf in s.protocol.types[t.type].leaves {
                if int(leaf.fragment)==t.driver {feed_bytes(&s.client,mem.slice_to_bytes(command.words[leaf.word:][:leaf.words]))}
            }
        }
        driver_apply(s,n,&r,&command)
    }
    core.world_settle(w)
}
