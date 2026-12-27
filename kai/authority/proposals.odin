package authority

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "mirai:kai"

PROPOSAL_SOLUTIONS_MAX :: 64
PROPOSAL_COMMENTS_MAX :: 512
PROPOSAL_REVIEWS_MAX :: 128
PROPOSAL_CHECKS_MAX :: 64
PROPOSAL_TITLE_MAX :: 256
PROPOSAL_BODY_MAX :: 32<<10

Proposal_Status :: enum u8 {Open,Merged,Closed}
Solution_Status :: enum u8 {Open,Merged,Closed}
Review_Verdict :: enum u8 {Comment,Approve,Request_Changes}
Check_Status :: enum u8 {Pending,Passed,Failed}

Proposal_Review :: struct {
    author:kai.Principal_Id,
    verdict:Review_Verdict,
    revision:kai.Revision,
    body:string,
    at:i64,
}

Proposal_Check :: struct {
    name:string,
    status:Check_Status,
    summary:string,
    at:i64,
}

Proposal_Solution :: struct {
    id:u16,
    status:Solution_Status,
    author:kai.Principal_Id,
    title:string,
    head,base:kai.Revision,
    commit_id:kai.Commit_Id,
    created_at,updated_at:i64,
    reviews:[dynamic]Proposal_Review,
    checks:[dynamic]Proposal_Check,
}

Proposal_Comment :: struct {
    id:u32,
    author:kai.Principal_Id,
    solution_id:u16,
    path:string,
    line:u32,
    revision:kai.Revision,
    body:string,
    at:i64,
}

Proposal :: struct {
    repo:kai.Repo_Id,
    number:u32,
    status:Proposal_Status,
    author:kai.Principal_Id,
    title,body,target_branch:string,
    merged_solution:u16,
    created_at,updated_at:i64,
    solutions:[dynamic]Proposal_Solution,
    comments:[dynamic]Proposal_Comment,
}

@(private)
proposal_text :: proc(text:string,title:=false) -> bool {
    if len(text)>(title?PROPOSAL_TITLE_MAX:PROPOSAL_BODY_MAX) || !utf8.valid_string(text) {return false}
    for c in text {
        if c==0x7f || c<' ' && (title || c!='\n' && c!='\t' && c!='\r') {return false}
    }
    return !title || strings.trim_space(text)!=""
}

@(private)
proposal_valid :: proc(p:^Proposal) -> bool {
    if p.repo=={} || p.number==0 || p.author=={} || p.status>max(Proposal_Status) ||
       !proposal_text(p.title,true) || !proposal_text(p.body) || !kai.branch_name_valid(p.target_branch) ||
       (p.status==.Merged)!=(p.merged_solution!=0) || int(p.merged_solution)>len(p.solutions) {return false}
    for &s,i in p.solutions {
        if int(s.id)!=i+1 || s.author=={} || s.head=={} || s.commit_id=={} || !proposal_text(s.title,true) ||
           s.status>max(Solution_Status) || (s.status==.Merged)!=(s.id==p.merged_solution) ||
           s.status==.Open && p.status!=.Open {return false}
        for x in s.reviews {
            if x.author=={} || x.revision=={} || x.verdict>max(Review_Verdict) || !proposal_text(x.body) {return false}
        }
        for x in s.checks {
            if !proposal_text(x.name,true) || x.status>max(Check_Status) || !proposal_text(x.summary) {return false}
        }
    }
    for x,i in p.comments {
        if int(x.id)!=i+1 || x.author=={} || int(x.solution_id)>len(p.solutions) ||
           (x.solution_id==0)!=(x.revision=={}) || (x.path=="")!=(x.line==0) ||
           x.path!="" && !path_valid(x.path) || x.body=="" || !proposal_text(x.body) {return false}
    }
    return true
}

proposal_bytes :: proc(p:^Proposal,a:=context.temp_allocator) -> ([]u8,Error) {
    w:=doc_writer(.Proposal,a)
    kai.write_value(&w,p.repo)
    kai.write_value(&w,u32le(p.number))
    kai.write_value(&w,p.status)
    kai.write_value(&w,p.author)
    kai.write_sized(&w,p.title)
    kai.write_sized(&w,p.body)
    kai.write_sized(&w,p.target_branch)
    kai.write_value(&w,u16le(p.merged_solution))
    kai.write_value(&w,i64le(p.created_at))
    kai.write_value(&w,i64le(p.updated_at))
    kai.write_value(&w,u16le(len(p.solutions)))
    for &s in p.solutions {
        kai.write_value(&w,u16le(s.id))
        kai.write_value(&w,s.status)
        kai.write_value(&w,s.author)
        kai.write_sized(&w,s.title)
        kai.write_value(&w,s.head)
        kai.write_value(&w,s.base)
        kai.write_value(&w,s.commit_id)
        kai.write_value(&w,i64le(s.created_at))
        kai.write_value(&w,i64le(s.updated_at))
        kai.write_value(&w,u16le(len(s.reviews)))
        for x in s.reviews {
            kai.write_value(&w,x.author)
            kai.write_value(&w,x.verdict)
            kai.write_value(&w,x.revision)
            kai.write_sized(&w,x.body)
            kai.write_value(&w,i64le(x.at))
        }
        kai.write_value(&w,u16le(len(s.checks)))
        for x in s.checks {
            kai.write_sized(&w,x.name)
            kai.write_value(&w,x.status)
            kai.write_sized(&w,x.summary)
            kai.write_value(&w,i64le(x.at))
        }
    }
    kai.write_value(&w,u16le(len(p.comments)))
    for x in p.comments {
        kai.write_value(&w,u32le(x.id))
        kai.write_value(&w,x.author)
        kai.write_value(&w,u16le(x.solution_id))
        kai.write_sized(&w,x.path)
        kai.write_value(&w,u32le(x.line))
        kai.write_value(&w,x.revision)
        kai.write_sized(&w,x.body)
        kai.write_value(&w,i64le(x.at))
    }
    if w.failed {return nil,.Out_Of_Memory}
    if len(w.data)>DOCUMENT_MAX {return nil,.Too_Large}
    return w.data[:],.None
}

@(private)
proposal_array :: proc(r:^kai.Reader,list:^[dynamic]$T,limit:int,a:runtime.Allocator) -> Error {
    n:=int(kai.read_value(r,u16le))
    if r.short || n>limit {return .Corrupt}
    if items,e:=make([dynamic]T,n,a);e==nil {list^=items;return .None}
    return .Out_Of_Memory
}

proposal_of_bytes :: proc(bytes:[]u8,a:=context.temp_allocator) -> (p:Proposal,error:Error) {
    r:=kai.Reader{data=body_of(bytes,.Proposal) or_return}
    p.repo=kai.read_value(&r,kai.Repo_Id)
    p.number=u32(kai.read_value(&r,u32le))
    p.status=kai.read_value(&r,Proposal_Status)
    p.author=kai.read_value(&r,kai.Principal_Id)
    p.title=kai.read_sized(&r)
    p.body=kai.read_sized(&r)
    p.target_branch=kai.read_sized(&r)
    p.merged_solution=u16(kai.read_value(&r,u16le))
    p.created_at=i64(kai.read_value(&r,i64le))
    p.updated_at=i64(kai.read_value(&r,i64le))
    proposal_array(&r,&p.solutions,PROPOSAL_SOLUTIONS_MAX,a) or_return
    for &s in p.solutions {
        s.id=u16(kai.read_value(&r,u16le))
        s.status=kai.read_value(&r,Solution_Status)
        s.author=kai.read_value(&r,kai.Principal_Id)
        s.title=kai.read_sized(&r)
        s.head=kai.read_value(&r,kai.Revision)
        s.base=kai.read_value(&r,kai.Revision)
        s.commit_id=kai.read_value(&r,kai.Commit_Id)
        s.created_at=i64(kai.read_value(&r,i64le))
        s.updated_at=i64(kai.read_value(&r,i64le))
        proposal_array(&r,&s.reviews,PROPOSAL_REVIEWS_MAX,a) or_return
        for &x in s.reviews {
            x.author=kai.read_value(&r,kai.Principal_Id)
            x.verdict=kai.read_value(&r,Review_Verdict)
            x.revision=kai.read_value(&r,kai.Revision)
            x.body=kai.read_sized(&r)
            x.at=i64(kai.read_value(&r,i64le))
        }
        proposal_array(&r,&s.checks,PROPOSAL_CHECKS_MAX,a) or_return
        for &x in s.checks {
            x.name=kai.read_sized(&r)
            x.status=kai.read_value(&r,Check_Status)
            x.summary=kai.read_sized(&r)
            x.at=i64(kai.read_value(&r,i64le))
        }
    }
    proposal_array(&r,&p.comments,PROPOSAL_COMMENTS_MAX,a) or_return
    for &x in p.comments {
        x.id=u32(kai.read_value(&r,u32le))
        x.author=kai.read_value(&r,kai.Principal_Id)
        x.solution_id=u16(kai.read_value(&r,u16le))
        x.path=kai.read_sized(&r)
        x.line=u32(kai.read_value(&r,u32le))
        x.revision=kai.read_value(&r,kai.Revision)
        x.body=kai.read_sized(&r)
        x.at=i64(kai.read_value(&r,i64le))
    }
    if r.short || r.at!=len(r.data) || !proposal_valid(&p) {return {},.Corrupt}
    return
}

@(private)
proposal_prefix :: proc(repo:kai.Repo_Id) -> string {
    return fmt.tprintf("%s/",doc_name("proposal",repo))
}

@(private)
proposal_numbers :: proc(b:Backing,repo:kai.Repo_Id) -> (out:[]u32,error:Error) {
    prefix:=proposal_prefix(repo)
    names:=b.list(b.data,prefix,context.temp_allocator) or_return
    numbers,me:=make([]u32,len(names),context.temp_allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    for name,i in names {
        text:=name[len(prefix):]
        n,ok:=strconv.parse_uint(text,10)
        if !ok || n==0 || n>uint(max(u32)) || fmt.tprintf("%d",n)!=text {return nil,.Corrupt}
        numbers[i]=u32(n)
    }
    slice.sort(numbers)
    return numbers,.None
}

@(private)
proposal_load :: proc(b:Backing,repo:kai.Repo_Id,number:u32) -> (p:Proposal,v:Version,error:Error) {
    bytes,held:=b.get(b.data,fmt.tprintf("%s%d",proposal_prefix(repo),number),context.temp_allocator) or_return
    p=proposal_of_bytes(bytes) or_return
    if p.repo!=repo || p.number!=number {return {},{},.Corrupt}
    return p,held,.None
}

proposal_read :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,number:u32,scoped:=false) -> (p:Proposal,error:Error) {
    return proposal_read_as(b,repo,user_of(b,key),number,scoped)
}
proposal_read_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,number:u32,scoped:=false) -> (p:Proposal,error:Error) {
    if !scoped {require_role_as(b,repo,actor,.Reader,context.temp_allocator) or_return}
    p,_=proposal_load(b,repo,number) or_return
    return
}

proposal_list :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,scoped:=false,after:u32=0,page:=false) -> (list:[]Proposal,error:Error) {
    return proposal_list_as(b,repo,user_of(b,key),scoped,after,page)
}
proposal_list_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,scoped:=false,after:u32=0,page:=false) -> (list:[]Proposal,error:Error) {
    if !scoped {require_role_as(b,repo,actor,.Reader,context.temp_allocator) or_return}
    numbers:=proposal_numbers(b,repo) or_return
    out:=make([dynamic]Proposal,context.temp_allocator)
    total:=0
    for n in numbers {
        if n<=after {continue}
        bytes,_:=b.get(b.data,fmt.tprintf("%s%d",proposal_prefix(repo),n),context.temp_allocator) or_return
        if page && total!=0 && total+len(bytes)>DOCUMENT_MAX {break}
        p:=proposal_of_bytes(bytes) or_return
        if p.repo!=repo || p.number!=n {return nil,.Corrupt}
        if _,e:=append(&out,p);e!=nil {return nil,.Out_Of_Memory}
        total+=len(bytes)+4
    }
    return out[:],.None
}

proposal_tips :: proc(b:Backing,repo:kai.Repo_Id) -> (out:[]kai.Revision,error:Error) {
    tips:=make([dynamic]kai.Revision,context.temp_allocator)
    numbers:=proposal_numbers(b,repo) or_return
    if len(numbers)==0 {return nil,.None}
    // A sweep or a chunk request needs only heads. Release each discussion
    // before reading the next one, even for repositories with years of history.
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,context.allocator,context.allocator)
    defer mem.dynamic_arena_destroy(&scratch)
    for n in numbers {
        context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
        defer free_all(context.temp_allocator)
        p,_:=proposal_load(b,repo,n) or_return
        for &s in p.solutions {
            if s.status==.Open {
                if _,e:=append(&tips,s.head);e!=nil {return nil,.Out_Of_Memory}
            }
        }
    }
    return tips[:],.None
}

// The list is only a hint. A conditional create wins a number, even when
// several callers read the same list. Numbers are never reused.
proposal_create :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,title,body,target:string,now:i64) -> (p:Proposal,error:Error) {
    return proposal_create_as(b,repo,user_of(b,key),title,body,target,now)
}
proposal_create_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,title,body,target:string,now:i64) -> (p:Proposal,error:Error) {
    doc:=repo_read(b,repo) or_return
    author:=actor
    if author=={} || repo_role(b,&doc,author)<.Reader {return {},.Unauthorized}
    numbers:=proposal_numbers(b,repo) or_return
    p={repo=repo,author=author,title=title,body=body,target_branch=target,created_at=now,updated_at=now}
    if len(numbers)>0 {p.number=numbers[len(numbers)-1]}
    for _ in 0..<UPDATE_TRIES {
        if p.number==max(u32) {return {},.Too_Large}
        p.number+=1
        if !proposal_valid(&p) {return {},.Invalid_Argument}
        bytes:=proposal_bytes(&p) or_return
        _,e:=b.put(b.data,fmt.tprintf("%s%d",proposal_prefix(repo),p.number),bytes,{})
        if e!=.Conflict {return p,e}
    }
    return {},.Busy
}

@(private)
Proposal_Op :: enum {Submit,Comment,Review,Check,Merge,Close}
@(private)
Proposal_Change :: struct {
    op:Proposal_Op,
    id:u16,
    head,base:kai.Revision,
    commit:kai.Commit_Id,
    text,path:string,
    line:u32,
    verdict:Review_Verdict,
    check:Proposal_Check,
}

@(private)
proposal_change :: proc(b:Backing,repo:kai.Repo_Id,who:Actor,number:u32,now:i64,q:Proposal_Change) -> (p:Proposal,error:Error) {
    for _ in 0..<UPDATE_TRIES {
        doc:=repo_read(b,repo) or_return
        actor:=actor_id(b,who)
        role:=repo_role(b,&doc,actor)
        if actor=={} || role<.Reader || q.op==.Review && !repo_is_member(b,&doc,actor) ||
           (q.op==.Merge || q.op==.Check) && role<.Writer {return {},.Unauthorized}
        v:Version
        p,v=proposal_load(b,repo,number) or_return
        if p.status!=.Open {return {},.Stale}
        s:^Proposal_Solution
        if q.id!=0 {
            if int(q.id)>len(p.solutions) {return {},.Missing}
            s=&p.solutions[q.id-1]
            if s.status!=.Open {return {},.Stale}
        } else if q.op!=.Submit && q.op!=.Comment && q.op!=.Close {return {},.Invalid_Argument}
        switch q.op {
        case .Submit:
            if s==nil {
                x:=Proposal_Solution{id=u16(len(p.solutions)+1),author=actor,title=p.title,created_at=now,
                    reviews=make([dynamic]Proposal_Review,context.temp_allocator),checks=make([dynamic]Proposal_Check,context.temp_allocator)}
                insert(&p.solutions,len(p.solutions),x,PROPOSAL_SOLUTIONS_MAX) or_return
                s=&p.solutions[len(p.solutions)-1]
            } else if s.author!=actor {return {},.Unauthorized}
            if q.text!="" {s.title=q.text}
            // Reviews name their revision. Checks describe only the latest head.
            if s.head!=q.head {clear(&s.checks)}
            s.head,s.base,s.commit_id=q.head,q.base,q.commit
        case .Comment:
            x:=Proposal_Comment{id=u32(len(p.comments)+1),author=actor,solution_id=q.id,path=q.path,line=q.line,body=q.text,at=now}
            if s!=nil {x.revision=s.head}
            insert(&p.comments,len(p.comments),x,PROPOSAL_COMMENTS_MAX) or_return
        case .Review:
            insert(&s.reviews,len(s.reviews),{actor,q.verdict,s.head,q.text,now},PROPOSAL_REVIEWS_MAX) or_return
        case .Check:
            x:=q.check
            x.at=now
            found:=false
            for &old in s.checks {if old.name==x.name {old=x;found=true;break}}
            if !found {insert(&s.checks,len(s.checks),x,PROPOSAL_CHECKS_MAX) or_return}
        case .Merge,.Close:
            if q.op==.Merge {
                if s.head!=q.head {return {},.Stale}
                s.status,p.status,p.merged_solution=.Merged,.Merged,q.id
            } else {
                if role<.Writer && actor!=(s==nil?p.author:s.author) {return {},.Unauthorized}
                if s==nil {p.status=.Closed} else {s.status=.Closed}
            }
            if p.status!=.Open {
                for &other in p.solutions {
                    if other.status==.Open {other.status,other.updated_at=.Closed,now}
                }
            }
        }
        if s!=nil {s.updated_at=now}
        p.updated_at=now
        if !proposal_valid(&p) {return {},.Invalid_Argument}
        bytes:=proposal_bytes(&p) or_return
        _,e:=b.put(b.data,fmt.tprintf("%s%d",proposal_prefix(repo),number),bytes,v)
        if e!=.Conflict {return p,e}
    }
    return {},.Busy
}

proposal_submit :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,n:u32,id:u16,title:string,head,base:kai.Revision,commit:kai.Commit_Id,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{device=key},n,now,{op=.Submit,id=id,text=title,head=head,base=base,commit=commit})
}
proposal_comment :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,n:u32,id:u16,path:string,line:u32,body:string,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{device=key},n,now,{op=.Comment,id=id,path=path,line=line,text=body})
}
proposal_comment_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,n:u32,id:u16,path:string,line:u32,body:string,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{principal=actor},n,now,{op=.Comment,id=id,path=path,line=line,text=body})
}
proposal_review :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,n:u32,id:u16,verdict:Review_Verdict,body:string,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{device=key},n,now,{op=.Review,id=id,verdict=verdict,text=body})
}
proposal_review_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,n:u32,id:u16,verdict:Review_Verdict,body:string,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{principal=actor},n,now,{op=.Review,id=id,verdict=verdict,text=body})
}
proposal_check_set :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,n:u32,id:u16,check:Proposal_Check,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{device=key},n,now,{op=.Check,id=id,check=check})
}
proposal_mark_merged :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,n:u32,id:u16,head:kai.Revision,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{device=key},n,now,{op=.Merge,id=id,head=head})
}
proposal_mark_merged_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,n:u32,id:u16,head:kai.Revision,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{principal=actor},n,now,{op=.Merge,id=id,head=head})
}
proposal_close :: proc(b:Backing,repo:kai.Repo_Id,key:kai.Key,n:u32,id:u16,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{device=key},n,now,{op=.Close,id=id})
}
proposal_close_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,n:u32,id:u16,now:i64) -> (Proposal,Error) {
    return proposal_change(b,repo,{principal=actor},n,now,{op=.Close,id=id})
}
