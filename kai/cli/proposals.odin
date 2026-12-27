package cli

import "core:fmt"
import "core:strconv"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/remote"

@(private)
proposal_number :: proc(text:string) -> (u32,bool) {
    for c in text {if c<'0' || c>'9' {return 0,false}}
    n,ok:=strconv.parse_uint(text,10)
    return u32(n),ok && n>0 && n<=uint(max(u32))
}

@(private)
proposal_args :: proc(a:^Args,sub:string) -> bool {
    q:=&a.proposal
    q.message=a.message
    q.submit=.Submit in a.flags
    n:=len(a.positionals)
    statuses:=card(a.flags&{.Open,.Merged,.Closed,.All})
    verdicts:=card(a.flags&{.Approve,.Request_Changes,.Comment})
    if sub!="new" && (q.body!="" || q.target!="" || q.submit) {return false}
    if sub!="comment" && (q.path!="" || q.line!=0) {return false}
    if sub!="review" && verdicts>0 {return false}
    if sub!="submit" && sub!="comment" && sub!="close" && q.solution!=0 {return false}
    if sub!="new" && sub!="submit" && sub!="comment" && sub!="review" && q.message!="" {return false}
    if sub=="" || sub=="list" {return n<=1 && statuses<=1}
    if statuses!=0 {return false}
    if sub=="new" {
        q.action=.New
        return n==1 && q.message!="" && (q.target=="" || vcs.branch_name_valid(q.target))
    }
    if n!=2 {return false}
    text:=strings.trim_prefix(a.positionals[1],"#")
    if sub=="review" || sub=="merge" || sub=="checkout" {
        slash:=strings.index_byte(text,'/')
        if slash<1 {return false}
        id,valid:=proposal_number(text[slash+1:])
        if !valid || id>authority.PROPOSAL_SOLUTIONS_MAX {return false}
        q.solution=u16(id)
        text=text[:slash]
    }
    valid:bool
    if q.number,valid=proposal_number(text);!valid {return false}
    switch sub {
    case "show": q.action=.Show
    case "submit": q.action=.Submit
    case "checkout": q.action=.Checkout
    case "comment":
        q.action=.Comment
        if q.message=="" || (q.path=="")!=(q.line==0) || q.path!="" && !vcs.path_valid(q.path) {return false}
    case "review":
        if verdicts!=1 {return false}
        q.action=.Review
        q.verdict=.Approve in a.flags?.Approve:.Request_Changes in a.flags?.Request_Changes:.Comment
    case "merge": q.action=.Merge
    case "close": q.action=.Close
    case: return false
    }
    return true
}

@(private)
proposal_print :: proc(p:^client.Proposal_Report,detail:bool) {
    fmt.printfln("#%d  %v  %s  -> %s  (%d %s)",p.number,p.status,p.title,p.target_branch,len(p.solutions),len(p.solutions)==1?"solution":"solutions")
    if !detail {return}
    if p.body!="" {fmt.println(p.body)}
    for &s in p.solutions {
        fmt.printfln("  #%d/%d  %v  %s  %s",p.number,s.id,s.status,s.title,s.commit_id[:8])
        for x in s.checks {fmt.printfln("    %s  %v  %s",x.name,x.status,x.summary)}
        for x in s.reviews {fmt.printfln("    %s  %v  %s",x.author[:8],x.verdict,x.body)}
    }
    for x in p.comments {
        fmt.printf("  %s",x.author[:8])
        if x.solution_id!=0 {fmt.printf("  #%d/%d",p.number,x.solution_id)}
        if x.path!="" {fmt.printf("  %s:%d",x.path,x.line)}
        fmt.printfln("  %s",x.body)
    }
}

@(private)
cmd_proposal :: proc(p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    if len(a.positionals)==0 || a.positionals[0]=="list" {
        list,e:=client.proposal_list(p,t)
        if e!=.None {return fail_why("proposal",t,e,&p.workspace)}
        reports:=make([dynamic]client.Proposal_Report,context.temp_allocator)
        status:authority.Proposal_Status=.Merged in a.flags?.Merged:.Closed in a.flags?.Closed:.Open
        for &x in list {
            if .All not_in a.flags && x.status!=status {continue}
            append(&reports,client.proposal_report(&x))
        }
        if .Json in a.flags {return print_report(reports[:])}
        for &x in reports {proposal_print(&x,false)}
        return 0
    }
    doc,e:=client.proposal(p,t,a.proposal)
    if e!=.None {return fail_why("proposal",t,e,&p.workspace)}
    report:=client.proposal_report(&doc)
    if .Json in a.flags {return print_report(report)}
    if a.proposal.action==.Checkout {
        fmt.printfln("Checked out #%d/%d.",doc.number,a.proposal.solution)
    } else {proposal_print(&report,true)}
    return 0
}
