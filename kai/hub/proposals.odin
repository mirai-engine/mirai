package hub

import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

@(private)
proposal_answer :: proc(se:^Caller,id:u32,bytes:[]u8) -> bool {
    head:=transmute([4]u8)u32le(id)
    rest:=bytes
    for len(rest)>kai.FRAME_FILL {
        if !kai.conn_send(se.c,.Proposal_Part,head[:],rest[:kai.FRAME_FILL]) {return false}
        rest=rest[kai.FRAME_FILL:]
    }
    return answer(se,id,rest)
}

@(private)
request_proposal :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    sv,b:=se.sv,se.sv.backing
    repo:=kai.read_value(r,kai.Repo_Id)
    n:u32
    if kind!=.Proposal_Create {n=u32(kai.read_value(r,u32le))}
    if r.short {return false}
    read:=kind==.Proposal_List || kind==.Proposal_Read
    if !session_may(se,team,repo,false) || !read && authority.user_of(b,se.key)=={} {return settle(se,id,.Unauthorized)}
    k,refusal:=store_take(sv,team,repo,kind==.Proposal_Submit || kind==.Proposal_Merge)
    if k==nil {return refuse_store(se,id,refusal)}
    defer store_done(sv,k)
    p:authority.Proposal
    e:authority.Error
    now:=time.now()._nsec
    #partial switch kind {
    case .Proposal_List:
        if !whole(r) {return false}
        list,le:=authority.proposal_list(b,repo,se.key,session_scope(se,team,.Read),n,true)
        if le!=.None {return settle(se,id,le)}
        w:=kai.writer_make(context.temp_allocator)
        for &item in list {
            bytes,be:=authority.proposal_bytes(&item)
            if be!=.None {return settle(se,id,be)}
            kai.write_value(&w,u32le(len(bytes)))
            kai.write_bytes(&w,bytes)
        }
        if w.failed {return settle(se,id,.Out_Of_Memory)}
        return proposal_answer(se,id,w.data[:])
    case .Proposal_Read:
        if !whole(r) {return false}
        p,e=authority.proposal_read(b,repo,se.key,n,session_scope(se,team,.Read))
    case .Proposal_Create:
        title:=kai.read_sized(r)
        body:=kai.read_sized(r)
        target:=kai.read_sized(r)
        if !whole(r) {return false}
        p,e=authority.proposal_create(b,repo,se.key,title,body,target,now)
    case:
        solution:=u16(kai.read_value(r,u16le))
        // Keep the chosen head and competing solutions stable from reading
        // the proposal until the branch and winner have both been written.
        if kind==.Proposal_Merge {sync.rw_mutex_lock(&k.gate.lock)} else {sync.rw_mutex_shared_lock(&k.gate.lock)}
        defer {
            if kind==.Proposal_Merge {sync.rw_mutex_unlock(&k.gate.lock)} else {sync.rw_mutex_shared_unlock(&k.gate.lock)}
        }
        #partial switch kind {
        case .Proposal_Comment:
            path:=kai.read_sized(r)
            line:=u32(kai.read_value(r,u32le))
            body:=kai.read_sized(r)
            if !whole(r) {return false}
            p,e=authority.proposal_comment(b,repo,se.key,n,solution,path,line,body,now)
        case .Proposal_Review:
            verdict:=kai.read_value(r,authority.Review_Verdict)
            body:=kai.read_sized(r)
            if !whole(r) {return false}
            p,e=authority.proposal_review(b,repo,se.key,n,solution,verdict,body,now)
        case .Proposal_Close:
            if !whole(r) {return false}
            p,e=authority.proposal_close(b,repo,se.key,n,solution,now)
        case .Proposal_Submit,.Proposal_Merge:
            head:kai.Revision
            title:string
            if kind==.Proposal_Submit {
                head=kai.read_value(r,kai.Revision)
                title=kai.read_sized(r)
                if head=={} {return settle(se,id,.Invalid_Argument)}
            }
            if !whole(r) {return false}
            failure:Proposal_Failure
            p,e=proposal_advance(se,k,team,kind,n,solution,head,title,now,&failure)
            if e==.Locked {return refuse_locked(se,id,&failure.lock)}
            if failure.refusal!=.None {return refuse(se,id,failure.refusal,failure.why)}
        }
    }
    if e!=.None {return settle(se,id,e)}
    if !read {http_notify(sv,repo,.proposals)}
    bytes,be:=authority.proposal_bytes(&p)
    if be!=.None {return settle(se,id,be)}
    return proposal_answer(se,id,bytes)
}

Proposal_Failure :: struct {refusal:kai.Refusal,why:string,lock:authority.Lock}

// Both transports hold k.gate.lock exclusively for a merge, shared for submit.
@(private)
proposal_advance :: proc(se:^Caller,k:^Kept,team:kai.Team_Id,kind:kai.Msg,n:u32,solution:u16,submitted:kai.Revision,title:string,now:i64,failure:^Proposal_Failure,principal:=kai.Principal_Id{}) -> (authority.Proposal,authority.Error) {
    sv,b,repo,head:=se.sv,se.sv.backing,k.repo,submitted
    actor:=principal
    if actor=={} {actor=authority.user_of(b,se.key)}
    doc,de:=authority.repo_read(b,repo)
    if de!=.None {return {},de}
    if kind==.Proposal_Merge && authority.repo_role(b,&doc,actor)<.Writer {return {},.Unauthorized}
    p,e:=authority.proposal_read_as(b,repo,actor,n)
    if e!=.None {return {},e}
    if p.status!=.Open {return {},.Stale}
    if int(solution)>len(p.solutions) || kind==.Proposal_Merge && solution==0 {return {},.Missing}
    if solution!=0 {
        x:=&p.solutions[solution-1]
        if x.status!=.Open {return {},.Stale}
        if kind==.Proposal_Merge {head=x.head} else if x.author!=actor {return {},.Unauthorized}
    }
    refs,re:=authority.refs_read_as(b,repo,actor)
    if re!=.None {return {},re}
    base:=authority.refs_branch(&refs,p.target_branch)
    gone,ge:=authority.refs_obliterated(&refs)
    if ge!=.None {return {},ge}
    known:=make([dynamic]kai.Revision,context.temp_allocator)
    for branch in refs.branches {append(&known,branch.target)}
    lacking,le:=kai.history_lacking(&k.s,known[:],head,gone)
    if le==.Unauthorized {return {},.Unauthorized}
    if le!=.None {return {},.Io}
    if lacking!=0 {return {},.Missing}
    object,oe:=kai.tree_names(&k.s,head,gone)
    if oe!=.None {return {},.Io}
    if object!={} {failure.refusal,failure.why=.Gone,GONE_WHY;return {},.Gone}
    if kind==.Proposal_Submit {
        if doc.visibility==.Public {
            _,why,no:=secrets_look(sv,k,team,repo,known[:],head)
            if no!=.None {failure.refusal,failure.why=no,why;return {},.Invalid_Argument}
        }
        c,ce:=kai.commit_get(&k.s,head,context.temp_allocator)
        if ce!=.None || store.commit(&k.s)!=.None {return {},.Io}
        p,e=authority.proposal_submit(b,repo,se.key,n,solution,title,head,base,c.id,now)
        if e==.None {ref_wrote(se,k,repo,head)}
    } else {
        stands:authority.Lock
        _,e=move_forward(se,k,&refs,p.target_branch,base,head,now,&stands,principal)
        if e==.Locked {failure.lock=stands;return {},.Locked}
        if e==.Moved {return {},.Diverged}
        if e!=.None {return {},e}
        ref_wrote(se,k,repo,head)
        p,e=authority.proposal_mark_merged_as(b,repo,actor,n,solution,head,now)
        server_event(sv,team,.Refs,repo)
    }
    return p,e
}
