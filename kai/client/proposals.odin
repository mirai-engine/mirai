package client

import "core:fmt"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

Proposal_Action :: enum {Show,New,Submit,Checkout,Comment,Review,Merge,Close}
Proposal_Request :: struct {
    action:Proposal_Action,
    number:u32,
    solution:u16,
    message,body,target,path:string,
    line:u32,
    submit:bool,
    verdict:authority.Review_Verdict,
}

proposal_list :: proc(p:^Project,t:^remote.Machine) -> (list:[]authority.Proposal,error:vcs.Error) {
    l:=project_of(p,t) or_return
    se:remote.Session
    repo_connect(t,l,&se) or_return
    defer remote.session_close(&se)
    list,error=remote.proposal_list(&se,l.repo)
    return list,remote.machine_said(t,&se,error)
}

// Publish only the public history of the current commit. In particular, no
// device backup, branch move or private overlay sync is part of a submission.
@(private)
proposal_upload :: proc(p:^Project,t:^remote.Machine,se:^remote.Session,l:remote.Link) -> (head:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    snapshot_said(w,t) or_return
    push_conflicts(p,t,"") or_return
    if why:=push_refused(p);why!="" {t.why=why;return {},.Invalid_Argument}
    head,_=push_closed(p,t,"") or_return
    refs:=remote.machine_refs_sync(t,se,l.repo) or_return
    doc,_,e:=remote.repo_read(se,l.repo)
    if e!=.None {return {},remote.machine_said(t,se,e)}
    held:=refs_targets(&refs)
    if doc.visibility==.Public {
        secrets_refuse(w.repo.s,&w.repo.graph,t,"the proposal",held,head,vcs.repo_working(&w.repo)) or_return
    }
    if e=remote.push(se,w.repo.s,l.repo,head,held);e!=.None {return {},push_said(t,se,e)}
    return
}

proposal :: proc(p:^Project,t:^remote.Machine,q:Proposal_Request) -> (doc:authority.Proposal,error:vcs.Error) {
    l:=project_of(p,t) or_return
    se:remote.Session
    repo_connect(t,l,&se) or_return
    defer remote.session_close(&se)
    repo,n,id:=l.repo,q.number,q.solution
    switch q.action {
    case .Show,.Checkout:
        doc,error=remote.proposal_read(&se,repo,n)
        if error==.None && q.action==.Checkout {
            if id==0 || int(id)>len(doc.solutions) {
                t.why=fmt.tprintf("there is no solution #%d/%d",n,id)
                return {},.Missing
            }
            head:=doc.solutions[id-1].head
            refs:=remote.machine_refs_sync(t,&se,repo) or_return
            if e:=remote.pull_graph(&se,t.store,repo,head,refs_targets(&refs));e!=.None {return {},remote.machine_said(t,&se,e)}
            files_bring(t,&se,&p.workspace,l,head,nil) or_return
            // An ordinary detached switch snapshots local changes and keeps
            // the current branch where it was.
            _=switch_to(p,t,{parents={head}},nil) or_return
        }
    case .New,.Submit:
        head:vcs.Revision
        if q.action==.Submit {
            // Before what it sends: a proposal that takes no solution, or a solution it has not.
            held,e:=remote.proposal_read(&se,repo,n)
            if e!=.None {return {},remote.machine_said(t,&se,e)}
            if held.status!=.Open {
                t.why=fmt.tprintf("proposal #%d is not open: a merged or closed one takes no solution",n)
                return {},.Invalid_Argument
            }
            if int(id)>len(held.solutions) {
                t.why=fmt.tprintf("there is no solution #%d/%d",n,id)
                return {},.Missing
            }
        }
        if q.action==.Submit || q.submit {head=proposal_upload(p,t,&se,l) or_return}
        if q.action==.New {
            doc,error=remote.proposal_create(&se,repo,q.message,q.body,q.target==""?vcs.BRANCH_DEFAULT:q.target)
            if error!=.None || !q.submit {return doc,remote.machine_said(t,&se,error)}
            n=doc.number
        }
        doc,error=remote.proposal_submit(&se,repo,n,id,head,q.message)
        if error!=.None && q.action==.New {
            t.why=fmt.tprintf("opened #%d, but the solution failed (%s). Retry with "+vcs.PROGRAM+" proposal submit %d",n,remote.session_why(&se,error),n)
            return {},error
        }
    case .Comment: doc,error=remote.proposal_comment(&se,repo,n,id,q.message,q.path,q.line)
    case .Review: doc,error=remote.proposal_review(&se,repo,n,id,q.verdict,q.message)
    case .Merge:
        doc,error=remote.proposal_merge(&se,repo,n,id)
        if error==.Locked {locked_why(t,&se,l);return {},error}
    case .Close: doc,error=remote.proposal_close(&se,repo,n,id)
    }
    return doc,remote.machine_said(t,&se,error)
}

// As on other reports, ids and revisions are hex and times are Unix ms.
Proposal_Report :: struct {
    repo:string,
    number:u32,
    status:authority.Proposal_Status,
    author,title,body,target_branch:string,
    merged_solution:u16,
    created_at,updated_at:i64,
    solutions:[]Solution_Report,
    comments:[]Comment_Report,
}

Solution_Report :: struct {
    id:u16,
    status:authority.Solution_Status,
    author,title,head,base,commit_id:string,
    created_at,updated_at:i64,
    reviews:[]Review_Report,
    checks:[]authority.Proposal_Check,
}

Review_Report :: struct {author:string,verdict:authority.Review_Verdict,revision,body:string,at:i64}
Comment_Report :: struct {id:u32,author:string,solution_id:u16,path:string,line:u32,revision,body:string,at:i64}

proposal_report :: proc(p:^authority.Proposal) -> (out:Proposal_Report) {
    a:=context.temp_allocator
    out={hex(p.repo[:]),p.number,p.status,hex(p.author[:]),p.title,p.body,p.target_branch,p.merged_solution,
        p.created_at/NS_PER_MS,p.updated_at/NS_PER_MS,make([]Solution_Report,len(p.solutions),a),make([]Comment_Report,len(p.comments),a)}
    for &s,i in p.solutions {
        x:=&out.solutions[i]
        x^={s.id,s.status,hex(s.author[:]),s.title,revision_text(s.head),revision_text(s.base),hex(s.commit_id[:]),
            s.created_at/NS_PER_MS,s.updated_at/NS_PER_MS,make([]Review_Report,len(s.reviews),a),make([]authority.Proposal_Check,len(s.checks),a)}
        for &r,j in s.reviews {x.reviews[j]={hex(r.author[:]),r.verdict,revision_text(r.revision),r.body,r.at/NS_PER_MS}}
        for check,j in s.checks {x.checks[j]=check;x.checks[j].at/=NS_PER_MS}
    }
    for &c,i in p.comments {
        out.comments[i]={c.id,hex(c.author[:]),c.solution_id,c.path,c.line,revision_text(c.revision),c.body,c.at/NS_PER_MS}
    }
    return
}
