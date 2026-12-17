package destruct

import "mirai:core"
import physics "plugins:physics/runtime"
import "mirai:std/base"
import mm "mirai:std/math"

// The events this end causes are recorded in the frame of the body they are
// about (Destruct_Events.applied), and those another end recorded apply here
// from that frame to where this end has that body (replay), in their order:
// a destructible made from the same mesh breaks the same wherever its bodies are.

// The next event of the sequence of a destructible, in the frame of its body.
@(private)
event_note :: proc(c:^Ctx,e:core.Entity,event:physics.Break_Event) {
    st:=core.edit(c.states,e)
    if st==nil || !physics.breakable_valid(c.view,st.handle) {return}
    count:=min(physics.breakable_pieces(c.view,st.handle,c.cache.infos),len(c.cache.infos))
    frame,_:=physics.body_pose(c.view,physics.breakable_body(c.view,st.handle))
    place:=max(u32)
    for piece,at in c.cache.infos[:count] {
        if piece.id==event.piece {place=u32(at)}
        // A piece the event cut left its frame to its halves.
        if piece.body!={} && (piece.id==event.piece || piece.parent==event.piece) {frame,_=physics.body_pose(c.view,piece.body)}
    }
    inverse:=conj(frame.q)
    st.sequence+=1
    if !core.events_push(&c.events.applied,Applied{e,{
        tick=event.tick,piece=place,kind=event.kind,
        point=mm.quat_rotate(inverse,event.point-frame.p),vector=mm.quat_rotate(inverse,event.vector),radius=event.radius,strain=event.strain,
        half_extents=event.half_extents,rotation=inverse*(event.rotation==0?mm.QUAT_IDENTITY:event.rotation),blend=event.blend,
    }}) {
        st.lost_applied+=1
        core.report(c.problems,e,"destruct.events","out of memory recording a fracture event")
    }
}

// The states, the poses, then the events, other ends or other ticks recorded,
// in the order asked. A destructible whose replay is not done takes no more
// replays in the tick. The impacts recorded in one tick of a destructible, which
// follow each other, apply together, as the step that recorded them applied them.
@(private)
replays_apply :: proc(c:^Ctx,states:[]State_Replay,poses:[]Pose_Replay,pose_values:[]Group_Pose,replays:[]Replay) {
    from:=len(c.events.replayed.items) // those of this tick come after
    for asked in states {
        done,failed:bool
        check:u32
        if st:=core.edit(c.states,asked.entity);st!=nil && physics.breakable_valid(c.view,st.handle) {
            done,failed=state_apply(c,asked.entity,st,asked)
            if done {check=physics.breakable_check(c.view,st.handle)}
        }
        core.push(&c.events.replayed,Replayed{entity=asked.entity,tag=asked.tag,state=true,done=done,failed=failed,check=check})
    }
    for asked in poses {
        st,has:=core.get(c.states,asked.entity)
        if !has || replay_stopped(c,asked.entity,from) || int(asked.first)+int(asked.count)>len(pose_values) {continue}
        given:=pose_values[asked.first:][:asked.count]
        if !physics.breakable_poses_apply(c.state,st.handle,given,asked.hold) {
            if physics.breakable_valid(c.view,st.handle) {
                core.report(c.problems,asked.entity,"destruct.replay_poses","poses of this Destructible were not applied: a position, rotation or velocity is not finite; replay poses written by destruct.poses")
            }
        } else if entry:=entry_find(c.cache,asked.entity);entry!=nil {
            debris_lives(c,entry,given)
        }
    }
    for first:=0;first<len(replays); {
        asked:=replays[first]
        count:=1
        if asked.record.kind==.Impact {
            for first+count<len(replays) {
                next:=replays[first+count]
                if next.entity!=asked.entity || next.record.kind!=.Impact || next.record.tick!=asked.record.tick {break}
                count+=1
            }
        }
        batch:=replays[first:][:count]
        first+=count
        if replay_stopped(c,asked.entity,from) {continue}
        st:=core.edit(c.states,asked.entity)
        entry:=entry_find(c.cache,asked.entity)
        done:=false
        check:u32
        if st!=nil && entry!=nil && physics.breakable_valid(c.view,st.handle) {
            done=events_replay(c,asked.entity,st,entry,batch)
            st.sequence+=u32(count)
            check=physics.breakable_check(c.view,st.handle)
        }
        for item in batch {
            // The check is of the last event of a tick of the other end.
            core.push(&c.events.replayed,Replayed{entity=item.entity,tag=item.tag,done=done && (item.check==0 || item.check==check),check=check})
        }
    }
}

@(private)
replay_stopped :: proc(c:^Ctx,e:core.Entity,from:int) -> bool {
    for item in c.events.replayed.items[from:] {
        if item.entity==e && !item.done {return true}
    }
    return false
}

// Events another end recorded, from the frame of the body each was recorded in to where this end has
// that body: one, or the impacts of one tick, which apply together. False when one does not apply here.
@(private)
events_replay :: proc(c:^Ctx,e:core.Entity,st:^Destructible_State,entry:^Entry,batch:[]Replay) -> bool {
    count:=min(physics.breakable_pieces(c.view,st.handle,c.cache.infos),len(c.cache.infos))
    impacts:=&c.cache.impacts
    clear(impacts)
    all:=true
    for asked in batch {
        record:=asked.record
        event:=physics.Break_Event{breakable=st.handle,piece=-1,kind=record.kind,region={radius=record.radius,half_extents=record.half_extents,blend=record.blend},strain=record.strain}
        frame:physics.Body_Pose
        if record.piece==max(u32) {
            frame,_=physics.body_pose(c.view,physics.breakable_body(c.view,st.handle))
        } else {
            if int(record.piece)>=count {all=false;continue}
            piece:=c.cache.infos[record.piece]
            if piece.body=={} {
                all&&=record.kind==.Remove
                continue
            }
            frame,_=physics.body_pose(c.view,piece.body)
            event.piece=piece.id
        }
        event.point=frame.p+mm.quat_rotate(frame.q,record.point)
        event.vector=mm.quat_rotate(frame.q,record.vector)
        event.rotation=frame.q*record.rotation
        if record.kind==.Impact {
            if _,err:=append(impacts,event);err!=nil {all=false}
            continue
        }
        event,_,_=physics.break_apply(c.state,event)
        event_applied(c,e,entry,event,false)
    }
    if len(impacts)>0 {
        physics.break_impacts(c.state,impacts[:])
        for event in impacts {event_applied(c,e,entry,event,false)}
    }
    return all
}

// The debris of a destructible lives as long as the poses replayed say (Group_Pose.remaining): what its fade
// is drawn by, back in time or held.
@(private)
debris_lives :: proc(c:^Ctx,entry:^Entry,poses:[]Group_Pose) {
    for pose,at in poses {
        if pose.remaining==max(u32) {continue}
        found:=-1
        // Poses list the bodies in the order mirror does.
        if at<len(entry.bodies) && entry.bodies[at].group==pose.group {
            found=at
        } else {
            for b,i in entry.bodies {if b.group==pose.group {found=i;break}}
        }
        if found>=0 && entry.bodies[found].debris {entry.bodies[found].expire=c.time.tick+u64(pose.remaining)}
    }
}

// Makes the destructible what the other end, or another tick, said it became,
// in place. Empty data makes a broken one again: the tick that follows makes
// it and the state is asked again, not done while that waits. failed: it does
// not apply here.
@(private)
state_apply :: proc(c:^Ctx,e:core.Entity,st:^Destructible_State,asked:State_Replay) -> (done,failed:bool) {
    remake :: proc(c:^Ctx,e:core.Entity,st:^Destructible_State) {
        physics.breakable_destroy(c.state,st.handle)
        core.add(c.states,e,Destructible_State{})
        // Whole until it is made again: drawn by its own mesh, without the entities of its groups.
        if entry:=entry_find(c.cache,e);entry!=nil {
            groups_end(c,e,entry)
            entry.mirrored=false
        }
        if core.has(c.elsewhere,e) {core.remove(c.elsewhere,e)}
    }
    if len(asked.data)==0 {
        if physics.breakable_revision(c.view,st.handle)==0 && st.sequence==0 {return true,false}
        remake(c,e,st)
        return
    }
    capacity:physics.Break_Capacities
    if !physics.breakable_state_apply(c.state,st.handle,asked.data,&capacity) {
        // shortfall_report names the settings. The existing bodies and proxies are intact.
        if capacity!={} {return false,c.authority!=.Client}
        core.report(c.problems,e,"destruct.replay_state","a state of this Destructible recorded on another end did not apply, so it is made whole again; if it repeats, the two ends fracture different meshes: give both the same assets")
        remake(c,e,st)
        return false,true
    }
    st.sequence=1
    if entry:=entry_find(c.cache,e);entry!=nil {entry.restated=true}
    return true,false
}

// The entity of a group of a broken destructible gets, in a network session,
// the Id every end draws alike from the Id of the destructible and the group.
@(private)
group_identify :: proc(c:^Ctx,owner,e:core.Entity,group:u32) {
    if c.authority==.Standalone {return}
    destructible:=core.id_of(c.ids,owner)
    if destructible==0 {return}
    state:=base.hash_combine(u64(destructible),u64(group)+1)
    // A replica that arrived first already holds this ID until it adopts the group.
    id:=base.entity_id_next(&state)
    core.add(c.ids,e,core.Id{id})
    core.push(&c.events.grouped,Grouped{owner=owner,entity=e,id=id})
}
