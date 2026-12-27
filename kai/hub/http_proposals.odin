package hub

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

Web_Review :: struct {author_handle,verdict,body,revision:string,created_ms:i64}
Web_Check :: struct {name,status,summary:string,updated_ms:i64}
Web_Solution :: struct {
    number:u16,title,author_handle,head,base,status:string,created_ms,updated_ms:i64,
    reviews:[]Web_Review,checks:[]Web_Check,
}
Web_Comment :: struct {id:u32,author_handle:string,solution:u16,path:string,line:u32,body,revision:string,created_ms:i64}
Web_Proposal :: struct {
    number:u32,title,body,author_handle,target_branch,status:string,
    created_ms,updated_ms:i64,winner:u16,solutions_count,approved_count,changes_requested_count,comments_count:int,
    solutions:Maybe([]Web_Solution) `json:",omitempty"`,
    comments:Maybe([]Web_Comment) `json:",omitempty"`,
}

@(private)
web_enum :: proc(x:$T) -> string {return strings.to_lower(fmt.tprintf("%v",x),context.temp_allocator)}

@(private)
web_proposal :: proc(r:^HTTP_Repo,p:^authority.Proposal,detail:bool) -> (out:Web_Proposal) {
    a:=context.temp_allocator
    out={number=p.number,title=p.title,body=p.body,author_handle=web_handle(r.catalog,p.author),
        target_branch=p.target_branch,status=web_enum(p.status),created_ms=p.created_at/WEB_MS,updated_ms=p.updated_at/WEB_MS,
        winner=p.merged_solution,solutions_count=len(p.solutions),comments_count=len(p.comments)}
    solutions:[]Web_Solution
    if detail {
        solutions=make([]Web_Solution,len(p.solutions),a)
        comments:=make([]Web_Comment,len(p.comments),a)
        out.comments,out.solutions=comments,solutions
        for x,i in p.comments {
            comments[i]={x.id,web_handle(r.catalog,x.author),x.solution_id,x.path,x.line,x.body,id_text(x.revision),x.at/WEB_MS}
        }
    }
    for s,i in p.solutions {
        seen:=make(map[kai.Principal_Id]bool,a)
        #reverse for x in s.reviews {
            if x.revision!=s.head || seen[x.author] || x.verdict==.Comment {continue}
            seen[x.author]=true
            if x.verdict==.Approve {out.approved_count+=1} else {out.changes_requested_count+=1}
        }
        if !detail {continue}
        row:=&solutions[i]
        row^={s.id,s.title,web_handle(r.catalog,s.author),id_text(s.head),id_text(s.base),web_enum(s.status),
              s.created_at/WEB_MS,s.updated_at/WEB_MS,make([]Web_Review,len(s.reviews),a),make([]Web_Check,len(s.checks),a)}
        for x,j in s.reviews {row.reviews[j]={web_handle(r.catalog,x.author),web_enum(x.verdict),x.body,id_text(x.revision),x.at/WEB_MS}}
        for x,j in s.checks {row.checks[j]={x.name,web_enum(x.status),x.summary,x.at/WEB_MS}}
    }
    return
}

@(private)
web_proposal_diff :: proc(r:^HTTP_Repo,p:^authority.Proposal) -> HTTP_Response {
    base,head:kai.Revision
    if pair:=r.query["compare"];pair!="" {
        left,right:=http_split(pair,',')
        a,b:=web_number(left),web_number(right)
        if a<=0 || b<=0 || a>len(p.solutions) || b>len(p.solutions) || a==b {return http_error(400)}
        base,head=p.solutions[a-1].head,p.solutions[b-1].head
    } else {
        n:=web_number(r.query["solution"])
        if n<=0 || n>len(p.solutions) {return http_error(400)}
        base,head=p.solutions[n-1].base,p.solutions[n-1].head
    }
    k,_:=store_take(r.sv,r.team,r.doc.id)
    if k==nil {return http_error(503)}
    defer store_done(r.sv,k)
    refs,e:=authority.refs_read_as(r.sv.backing,r.doc.id,r.user.id)
    if e!=.None {return web_result(e)}
    tips,_,read:=shown_tips(r.sv,k,&refs,.Anyone)
    if !read || !tips_reach(r.sv,k,tips,head) || base!={} && !tips_reach(r.sv,k,tips,base) {return http_error(404)}
    files,ok:=web_diff(r,k,base,head)
    if !ok {return http_error(404)}
    return http_json(struct {files:[]Web_Change}{files})
}

@(private)
web_proposals :: proc(r:^HTTP_Repo,tail:string) -> HTTP_Response {
    b,id,actor:=r.sv.backing,r.doc.id,r.user.id
    now:=time.now()._nsec
    number,action:=http_split(tail,'/')
    n:=web_number(number)
    if tail!="" && n<1 {return http_error(400)}
    p:authority.Proposal
    e:authority.Error
    if r.method=="GET" {
        if tail=="" {
            status:=r.query["status"]
            if status!="" && status!="all" && status!="open" && status!="merged" && status!="closed" {return http_error(400)}
            list,le:=authority.proposal_list_as(b,id,actor)
            if le!=.None {return web_result(le)}
            items:=make([dynamic]Web_Proposal,context.temp_allocator)
            #reverse for &x in list {
                if status!="" && status!="all" && status!=web_enum(x.status) {continue}
                append(&items,web_proposal(r,&x,false))
            }
            return http_json(struct {proposals:[]Web_Proposal}{items[:]})
        }
        p,e=authority.proposal_read_as(b,id,actor,u32(n))
        if e!=.None {return web_result(e)}
        if action=="diff" {return web_proposal_diff(r,&p)}
        if action!="" {return http_error(404)}
        return http_json(web_proposal(r,&p,true))
    }
    if r.method!="POST" {return http_error(405)}
    if tail=="" {
        input:struct {title,body,target_branch:string}
        if !web_body(r.q,&input) {return http_error(400)}
        if input.target_branch=="" {input.target_branch=kai.BRANCH_DEFAULT}
        p,e=authority.proposal_create_as(b,id,actor,input.title,input.body,input.target_branch,now)
    } else {
        input:struct {solution:u16,path,body,verdict:string,line:u32}
        if !web_body(r.q,&input) {return http_error(400)}
        k,_:=store_take(r.sv,r.team,id,action=="merge")
        if k==nil {return http_error(503)}
        defer store_done(r.sv,k)
        if action=="merge" {sync.rw_mutex_lock(&k.gate.lock)} else {sync.rw_mutex_shared_lock(&k.gate.lock)}
        defer {
            if action=="merge" {sync.rw_mutex_unlock(&k.gate.lock)} else {sync.rw_mutex_shared_unlock(&k.gate.lock)}
        }
        switch action {
        case "comments": p,e=authority.proposal_comment_as(b,id,actor,u32(n),input.solution,input.path,input.line,input.body,now)
        case "reviews":
            verdict:authority.Review_Verdict
            switch input.verdict {
            case "approve": verdict=.Approve
            case "request_changes": verdict=.Request_Changes
            case "comment": verdict=.Comment
            case: return http_error(400)
            }
            p,e=authority.proposal_review_as(b,id,actor,u32(n),input.solution,verdict,input.body,now)
        case "close": p,e=authority.proposal_close_as(b,id,actor,u32(n),input.solution,now)
        case "merge":
            caller:=Caller{sv=r.sv,key=r.key}
            failure:Proposal_Failure
            p,e=proposal_advance(&caller,k,r.team,.Proposal_Merge,u32(n),input.solution,{},"",now,&failure,actor)
            if e==.Locked {return http_error(409,fmt.tprintf("Locked: %s",failure.lock.path))}
        case: return http_error(404)
        }
    }
    if e!=.None {return web_result(e)}
    http_notify(r.sv,id,.proposals)
    return http_json(web_proposal(r,&p,true))
}
