package destruct_multiplayer

import "mirai:core"
import "mirai:engine/scene"
import destruct "plugins:destruct/runtime"
import multiplayer "plugins:multiplayer/runtime"
import physics "plugins:physics/runtime"
import "mirai:std/base"

// Destruction over the network, as a journal (multiplayer.Journal) keyed by
// the Id of each destructible. The server is the only one that damages: every
// fracture event it applies (destruct.Destruct_Events.applied) is an
// operation, the last of a destructible in the tick with the check of what it
// became, and each client replays it on its own destructible, made from the
// same mesh; a fracture of a tick it already simulated takes it back there.
// The part of a destructible is its whole state, which the server offers each
// connection that enters its world and gives a client whose pieces stop
// matching. Nothing of the pieces travels.
//
// The bodies that come off, debris aside, are entities with the Id both ends
// draw alike (destruct.Grouped), replicated by the server as bodies; the
// client binds them to its own groups. Debris has no entity: it is of each end.

DESTRUCT_JOURNAL :: u32(0x64657374)

#assert(size_of(destruct.Fracture_Record)<=multiplayer.JOURNAL_BODY)

// One for each World, never copied.
@(storage,life="world_host",replay_driver)
Destruct_Net :: struct {
    journal:multiplayer.Journal,
    offered:core.Entity_Map(Resync),
    seen:core.Seen,
}

@(private)
Resync :: struct {handle:physics.Breakable_Handle,version:u32}

destruct_net_free :: proc(n:^Destruct_Net) {
    multiplayer.journal_free(&n.journal)
    core.entity_map_destroy(&n.offered)
}

// The first published pose names the fracture journal and its replay groups.
@(step="fixed",stage="react",before="destruct_net_follow destruct_step")
destruct_net_spawn :: proc(
    authority:core.Ref(core.Network),commands:core.Commands,objects:^core.Table(multiplayer.Replicate,.Read),
    configs:^core.Table(destruct.Destructible,.Read),ids:^core.Table(core.Id,.Read),time:core.Time,
) {
    if authority.role!=.Server || time.resimulating {return}
    seed:=time.tick
    for row in 0..<core.count(configs) {
        e:=core.entity_at(configs,row)
        if core.id_of(ids,e)!=0 || !core.has(objects,e) {continue}
        core.commands_add(commands,e,core.Id{core.id_new(commands.entities,&seed)})
    }
}

@(step="fixed",stage="end",before="net_tick_tail")
destruct_net_publish_ids :: proc(
    authority:core.Ref(core.Network),commands:core.Commands,objects:^core.Table(multiplayer.Replicate,.Read),
    configs:^core.Table(destruct.Destructible,.Read),ids:^core.Table(core.Id,.Read),time:core.Time,
) {
    destruct_net_spawn(authority,commands,objects,configs,ids,time)
}

@(private)
net_world :: proc(n:^Destruct_Net,root:core.Ref(scene.Scene_Root)) {
    if multiplayer.journal_world(&n.journal,DESTRUCT_JOURNAL,root) {
        core.entity_map_clear(&n.offered)
        n.seen={}
    }
}

@(private)
key_of :: proc(ids:^core.Table(core.Id,$A),e:core.Entity) -> multiplayer.Journal_Key {return {u64(core.id_of(ids,e)),0}}

@(step="fixed",stage="begin")
destruct_net_receive :: proc(inbox:multiplayer.Journal_Inbox,authority:core.Ref(core.Network),n:^Destruct_Net,time:core.Time,rewinds:^multiplayer.Net_Rewinds,root:core.Ref(scene.Scene_Root),problems:^core.Problems) {
    net_world(n,root)
    if authority.role==.Standalone {return}
    multiplayer.journal_receive(&n.journal,inbox,authority.role==.Server,0,time,rewinds,true,0,problems)
}

// Client, before destruct replays in the tick: what the journal hands of each destructible.
@(step="fixed",stage="react")
destruct_net_follow :: proc(
    authority:core.Ref(core.Network),n:^Destruct_Net,time:core.Time,requests:^destruct.Destruct_Requests,physics_state:core.Ref(physics.Physics_State),
    destructibles:^core.Table(destruct.Destructible,.Read),states:^core.Table(destruct.Destructible_State,.Read),ids:^core.Table(core.Id,.Read),root:core.Ref(scene.Scene_Root),
) {
    net_world(n,root)
    if authority.role!=.Client || !physics_state.ready {return}
    for row in 0..<core.count(destructibles) {
        e:=core.entity_at(destructibles,row)
        st,made:=core.get(states,e)
        if !made || core.id_of(ids,e)==0 || !physics.breakable_valid(physics_state,st.handle) {continue}
        for due in multiplayer.journal_due(&n.journal,key_of(ids,e),time,0) {
            if due.part!=nil {
                destruct.state_replay(requests,e,due.part.bytes,due.tag)
            } else {
                destruct.replay(requests,e,(^destruct.Fracture_Record)(&due.op.body)^,u32(due.op.check),due.tag)
            }
        }
    }
}

// After destruct in the tick. Server: the events it applied are published,
// and the broken destructibles go to the connections that entered or asked.
// Client: what the replays did. Both: the entities of the bodies that came
// off stand for them on the network.
@(step="fixed",stage="react")
destruct_net_send :: proc(
    authority:core.Ref(core.Network),n:^Destruct_Net,time:core.Time,outbox:^multiplayer.Net_Outbox,spawns:^multiplayer.Net_Spawns,session:core.Ref(multiplayer.Net_Session),
    connections:core.Ref(multiplayer.Net_Connections),
    events:core.Ref(destruct.Destruct_Events),physics_state:core.Ref(physics.Physics_State),commands:core.Commands,
    states:^core.Table(destruct.Destructible_State,.Read),ids:^core.Table(core.Id,.Read),objects:^core.Table(multiplayer.Replicate,.Read),entities:core.Ref(core.Entities),root:core.Ref(scene.Scene_Root),problems:^core.Problems,
) {
    j:=&n.journal
    net_world(n,root)
    if authority.role==.Standalone || !physics_state.ready {return}
    if authority.role==.Server {
        items:=events.applied.items
        for applied,at in items {
            if core.id_of(ids,applied.entity)==0 {continue}
            op:=multiplayer.Journal_Op{key=key_of(ids,applied.entity),low={0,0,0},high={-1,-1,-1}}
            (^destruct.Fracture_Record)(&op.body)^=applied.record
            last:=true
            for later in items[at+1:] {last &&= later.entity!=applied.entity}
            if st,found:=core.get(states,applied.entity);last && found && physics.breakable_valid(physics_state,st.handle) {op.check=u64(physics.breakable_check(physics_state,st.handle))}
            multiplayer.journal_publish(j,outbox,op,time)
        }
        multiplayer.journal_connections(j,connections)
        core.entity_map_prune(&n.offered,states,core.changes(states,&n.seen))
        for row in 0..<core.count(states) {
            st:=core.at(states,row)
            e:=core.entity_at(states,row)
            if core.id_of(ids,e)==0 || !physics.breakable_valid(physics_state,st.handle) {continue}
            key:=key_of(ids,e)
            version:=destruct.resync_version(physics_state,st)
            sent:=core.entity_map_get(&n.offered,e)
            if version!=0 && (sent==nil || sent.handle!=st.handle || sent.version!=version) {
                // A queued serve retries packing and backpressure independently of later events.
                queued:=true
                for peer in j.entered {
                    if !multiplayer.journal_offer(j,peer,key,true) {queued=false}
                }
                if queued {_,queued=core.entity_map_put(&n.offered,e,Resync{st.handle,version})}
                if !queued {core.report(problems,e,"destruct.net_memory","could not queue a base, retrying")}
            }
            if connections.ptr==nil || len(connections.items)==0 || (version==0 && st.sequence==0 &&
                physics.breakable_state_version(physics_state,st.handle)==0) {continue}
            for event in connections.items {
                if event.kind==.Entered {multiplayer.journal_offer(j,event.connection,key,true)}
            }
        }
        for sv in multiplayer.journal_serves(j,outbox,time) {
            sv.whole=true
            e:=core.entity_of(entities.ptr,base.Entity_Id(sv.key[0]))
            st,found:=core.get(states,e)
            if !found || !physics.breakable_valid(physics_state,st.handle) {multiplayer.journal_part(j,sv,nil,true);continue}
            size:=physics.breakable_state_size(physics_state,st.handle)
            if size<=0 || size>multiplayer.JOURNAL_PART_BYTES {
                core.report(problems,e,"destruct.net_size","fracture base exceeds the journal limit")
                continue
            }
            buffer,ok:=multiplayer.journal_buffer(j,size)
            if !ok || physics.breakable_state_write(physics_state,st.handle,buffer)!=size ||
                !multiplayer.journal_part(j,sv,buffer,true) {
                core.report(problems,e,"destruct.net_memory","could not pack a fracture base, retrying")
            }
        }
    } else {
        for item in events.replayed.items {
            result:=multiplayer.Journal_Result.Done
            if !item.done {result=item.state && !item.failed?.Again:.Failed}
            multiplayer.journal_result(j,item.tag,result,u64(item.check),time)
        }
        multiplayer.journal_flush(j,outbox,time,session)
    }
    for group in events.grouped.items {
        if authority.role==.Server {
            if held,found:=core.get(objects,group.owner);found {
                core.commands_add(commands,group.entity,multiplayer.Replicate{audience=held.audience,priority=held.priority,radius=multiplayer.REPLICATE_DEFAULT.radius})
            }
        } else {
            multiplayer.predict_kept(spawns,group.entity)
        }
    }
}
