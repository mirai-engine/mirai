package editor

import "core:fmt"
import "core:log"
import "core:mem"
import "core:sync"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// One build restart only. Public identifiers bind the new offer to this
// project and device. Kai issues new introductions and the transport new keys.
@(private)
Live_Reopen :: struct #packed {
    server_key:vcs.Key,
    repo:vcs.Repo_Id,
    device:vcs.Key,
    code:store.Hash,
    proposals:store.Hash,
    name:[COLLAB_NAME_BYTES]u8,
    port:u16le,
}

@(private)
live_reopen_read :: proc(r:^Live_Reopen,text:string) -> bool {
    return vcs.hex_parse(text,mem.ptr_to_bytes(r)) && r.server_key!={} && r.repo!={} &&
           r.device!={} && r.code!={} && r.port!=0 && r.name[len(r.name)-1]==0
}

@(private)
live_reopen_matches :: proc(r:Live_Reopen,link:remote.Link,device:vcs.Key,code:store.Hash) -> bool {
    _,key,ok:=vcs.server_parse(link.server)
    return ok && r.server_key==key && r.repo==link.repo && r.device==device && r.code==code
}

@(private)
live_reopening :: proc(c:^Collab) -> bool {
    return c.asked.role==.Host && c.asked.reopen.device!={}
}

@(private)
live_reopen_pass :: proc(s:^Session,extra:[]string,command:^[dynamic]string) -> bool {
    if len(extra)!=1 || extra[0]!="--built" || !collab_hosting(s) {return false}
    st:=collab_state(s)
    sync.mutex_lock(&st.link.lock)
    open:=st.link.step==.Open && st.link.writes
    sync.mutex_unlock(&st.link.lock)
    if !open || st.host_key=={} || st.port<=0 || st.port>65535 {return false}
    code,ok:=live_code_hash(s.project_root)
    if !ok || code_fingerprint(s.project_root)!=s.build.started_sources {
        log.warn("The sources changed during the build. Build again before sharing.")
        return false
    }
    r:=Live_Reopen{
        server_key=st.server_key,repo=st.repo,device=st.host_key,code=code,
        port=u16le(st.port),
    }
    if !live_reopen_save(s,st,&r) {return false}
    c:=collab_of(s)
    copy(r.name[:],c.name[:c.name_length])
    buffer,e:=make([]u8,2*size_of(r),context.temp_allocator)
    if e!=nil || reserve(command,len(command^)+2)!=nil {return false}
    append(command,"--resume-live",vcs.hex_text(mem.ptr_to_bytes(&r),buffer))
    return true
}

// Only the digest travels on the command line. Unreferenced objects stay
// local for the store's grace period, including on a failed process start.
@(private)
Live_Saved_Proposal :: struct #packed {
    key:vcs.Key,
    client:u64,
    their:u32,
    id:u64,
    name:[COLLAB_NAME_BYTES]u8,
    message:store.Hash, // empty for an acceptance owed to the returning guest
}

@(private)
live_reopen_save :: proc(s:^Session,st:^Collab_State,r:^Live_Reopen) -> bool {
    saved:[2*LIVE_PROPOSALS]Live_Saved_Proposal
    n:=copy(saved[:],st.live.accepted[:])
    for &p in st.live.pending {
        if p.validation==.Loading && p.local {continue}
        if n>=len(saved) || p.validation==.Loading && len(st.live.accepted)>=LIVE_PROPOSALS {return false}
        item:=&saved[n]
        n+=1
        item^={key=p.key,client=p.client,their=p.their,id=u64(p.id),name=p.name}
        if p.validation!=.Loading {
            e:store.Error
            if item.message,e=store.put(&s.store,p.message);e!=.None {return false}
        }
    }
    if n>0 {
        e:store.Error
        r.proposals,e=store.put(&s.store,mem.slice_to_bytes(saved[:n]))
        if e!=.None || store.commit(&s.store)!=.None {return false}
    }
    if st.build_pending {
        if rev,e:=live_build_revision(s,st);e!=.None || rev=={} {return false}
    }
    return true
}

// Reparse queued bytes and repeat validation against the reopened project.
// No work handles, rollback buffers or prior authorizations cross processes.
@(private)
live_reopen_restore :: proc(s:^Session,st:^Collab_State,address:store.Hash) -> bool {
    if address=={} {return true}
    saved:[2*LIVE_PROPOSALS]Live_Saved_Proposal
    bytes,e:=vcs.file_bytes(&s.store,address,context.temp_allocator,size_of(saved))
    if e!=.None || len(bytes)==0 || len(bytes)%size_of(Live_Saved_Proposal)!=0 {return false}
    copy(mem.slice_to_bytes(saved[:]),bytes)
    l:=&st.live
    for &item in saved[:len(bytes)/size_of(Live_Saved_Proposal)] {
        local:=item.client==0
        if item.key=={} || local!=(item.key==st.host_key) || item.id==0 ||
           item.id>=u64(max(int)) || item.name[len(item.name)-1]!=0 {return false}
        l.ids=max(l.ids,int(item.id))
        if item.message=={} {
            if local || len(l.accepted)>=LIVE_PROPOSALS {return false}
            if _,err:=append(&l.accepted,item);err!=nil {return false}
            continue
        }
        if len(l.pending)>=LIVE_PROPOSALS {return false}
        limit:=min(LIVE_MESSAGE_BYTES,LIVE_HELD_BYTES-l.held)
        data,read:=vcs.file_bytes(&s.store,item.message,context.allocator,i64(limit))
        defer delete(data)
        if read!=.None || len(data)==0 || data[0]!=u8(Collab_Message.Proposal) {return false}
        p,why:=live_parse(s,data)
        if why!="" {return false}
        p.id,p.client,p.key,p.local=int(item.id),item.client,item.key,local
        p.name,p.name_length=item.name,len(base.text_get(item.name[:]))
        if local {l.sent_ids=max(l.sent_ids,p.their)}
        else {p.away_until=collab_now(st)+time.duration_seconds(LIVE_REOPEN_WAIT)}
        if p.their!=item.their || reserve(&l.pending,len(l.pending)+1)!=nil {
            live_proposal_free(&p)
            return false
        }
        append(&l.pending,p)
        l.held+=len(p.message)
    }
    return true
}

// A queued answer on the old socket cannot be relied on after host_destroy.
@(private)
live_reopen_confirm :: proc(st:^Collab_State,from:int) {
    peer:=&st.peers[from]
    for i:=len(st.live.accepted)-1;i>=0;i-=1 {
        item:=&st.live.accepted[i]
        if item.key!=peer.key || item.client!=peer.client {continue}
        live_answer_send(st,from,item.their,.Accepted,"")
        unordered_remove(&st.live.accepted,i)
    }
}

@(private)
live_reopen_failed :: proc(s:^Session,why:string) {
    message:=fmt.tprintf("The live session could not reopen. %s",why)
    base.text_set(collab_of(s).failure[:],message)
    log.error(message)
    notify(s,message)
}

LIVE_REOPEN_WAIT :: 90*time.Second

// The old session can still be listed when its final datagrams arrive.
// A build can restart the editor without changing the project's revision.
@(private)
live_reopened :: proc(list:[]remote.Live_Session,previous:^Live_Open) -> bool {
    fresh:=false
    for x in list {
        if x.repo!=previous.link.repo || x.host!=previous.host {continue}
        if x.node==previous.session || x.node=={} {return false}
        fresh=true
    }
    return fresh
}

@(private)
live_reopen_wait :: proc(link:^Collab_Link,se:^remote.Session) -> (list:[]remote.Live_Session,why:string) {
    previous:=link.previous
    if previous==nil || previous.session=={} || previous.host!=link.prepare.host ||
       previous.link.repo!=link.repo {
        return nil,"The previous session is unknown. Join again."
    }
    TIMEOUT :: "The host did not reopen the session in time. Join again."
    REVOKED :: "The host or this device lost access to the live session."
    budget :: proc(se:^remote.Session,started:time.Tick) -> bool {
        left:=LIVE_REOPEN_WAIT-time.tick_since(started)
        se.patience=min(left,remote.REQUEST_SECONDS*time.Second)
        return left>0
    }
    patience:=se.patience
    defer se.patience=patience
    started:=link.prepare.started
    if !budget(se,started) {return nil,TIMEOUT}
    if e:=remote.watch_repo(se,link.repo);e!=.None {
        if e==.Unauthorized {return nil,REVOKED}
        return nil,ka.session_why(se,e)
    }
    for !sync.atomic_load(&link.stop) {
        free_all(context.temp_allocator)
        if !budget(se,started) {return nil,TIMEOUT}
        // Presence is authoritative for both members. Team_Read hides the
        // host's per-repository grants from guests who aren't admins.
        peers,e:=remote.presence(se,link.repo)
        if e==.Unauthorized {return nil,REVOKED}
        if e!=.None {return nil,ka.session_why(se,e)}
        member:=false
        for p in peers {if p.key==previous.host {member=true;break}}
        if !member {return nil,REVOKED}
        if !budget(se,started) {return nil,TIMEOUT}
        list,e=remote.live_list(se,link.repo)
        if e!=.None {return nil,ka.session_why(se,e)}
        if !budget(se,started) {return nil,TIMEOUT}
        if live_reopened(list,previous) {return list,""}
        for {
            event,e:=remote.event_wait(se,min(se.patience,time.Second),
                grace=min(se.patience,COLLAB_LINK_GRACE))
            if e!=.None {return nil,ka.session_why(se,e)}
            if !budget(se,started) {return nil,TIMEOUT}
            if event.kind==.None || event.lost || event.kind==.Team ||
               event.kind==.Sessions && event.repo==link.repo {break}
        }
    }
    return nil,"The live join was cancelled."
}
