package remote

import "mirai:kai"
import "mirai:kai/authority"

// Copy even a single frame. Strings of the result point into this document,
// never the session buffer reused by the next request.
@(private)
proposal_call :: proc(l:^Session,kind:kai.Msg,w:^kai.Writer) -> (bytes:[]u8,error:kai.Error) {
    if w.failed || len(w.data)>kai.FRAME_FILL {return nil,.Invalid_Argument}
    id:=ask(l,kind,w.data[:]) or_return
    out:=kai.writer_make(context.temp_allocator)
    flights:=[1]Flight{{id=id,proposal=&out}}
    _,last:=answer_any(l,flights[:]) or_return
    if len(out.data)+len(last)>authority.DOCUMENT_MAX+4 {return nil,session_fail(l,.Corrupt)}
    kai.write_bytes(&out,last)
    if out.failed {return nil,.Out_Of_Memory}
    return out.data[:],.None
}

proposal_list :: proc(l:^Session,repo:kai.Repo_Id) -> (list:[]authority.Proposal,error:kai.Error) {
    result:=make([dynamic]authority.Proposal,context.temp_allocator)
    after:u32
    for {
        w:=body_make(repo)
        kai.write_value(&w,u32le(after))
        r:=kai.Reader{data=proposal_call(l,.Proposal_List,&w) or_return}
        if len(r.data)==0 {return result[:],.None}
        for r.at<len(r.data) {
            n:=int(kai.read_value(&r,u32le))
            p,e:=authority.proposal_of_bytes(kai.read_bytes(&r,n))
            if r.short || e!=.None || p.repo!=repo || p.number<=after {return nil,session_fail(l,.Corrupt)}
            after=p.number
            if _,me:=append(&result,p);me!=nil {return nil,.Out_Of_Memory}
        }
    }
}

@(private)
proposal_result :: proc(l:^Session,kind:kai.Msg,repo:kai.Repo_Id,n:u32,w:^kai.Writer) -> (p:authority.Proposal,error:kai.Error) {
    bytes:=proposal_call(l,kind,w) or_return
    e:authority.Error; p,e=authority.proposal_of_bytes(bytes)
    if e!=.None || p.repo!=repo || kind!=.Proposal_Create && p.number!=n {return {},session_fail(l,.Corrupt)}
    return p,.None
}

proposal_read :: proc(l:^Session,repo:kai.Repo_Id,n:u32) -> (authority.Proposal,kai.Error) {
    w:=body_make(repo)
    kai.write_value(&w,u32le(n))
    return proposal_result(l,.Proposal_Read,repo,n,&w)
}

proposal_create :: proc(l:^Session,repo:kai.Repo_Id,title:string,body:="",target:=kai.BRANCH_DEFAULT) -> (authority.Proposal,kai.Error) {
    w:=body_make(repo)
    kai.write_sized(&w,title)
    kai.write_sized(&w,body)
    kai.write_sized(&w,target)
    return proposal_result(l,.Proposal_Create,repo,0,&w)
}

@(private)
proposal_body :: proc(repo:kai.Repo_Id,n:u32,id:u16) -> kai.Writer {
    w:=body_make(repo)
    kai.write_value(&w,u32le(n))
    kai.write_value(&w,u16le(id))
    return w
}

proposal_submit :: proc(l:^Session,repo:kai.Repo_Id,n:u32,id:u16,head:kai.Revision,title:="") -> (authority.Proposal,kai.Error) {
    w:=proposal_body(repo,n,id)
    kai.write_value(&w,head)
    kai.write_sized(&w,title)
    return proposal_result(l,.Proposal_Submit,repo,n,&w)
}

proposal_comment :: proc(l:^Session,repo:kai.Repo_Id,n:u32,id:u16,body:string,path:="",line:u32=0) -> (authority.Proposal,kai.Error) {
    w:=proposal_body(repo,n,id)
    kai.write_sized(&w,path)
    kai.write_value(&w,u32le(line))
    kai.write_sized(&w,body)
    return proposal_result(l,.Proposal_Comment,repo,n,&w)
}

proposal_review :: proc(l:^Session,repo:kai.Repo_Id,n:u32,id:u16,verdict:authority.Review_Verdict,body:="") -> (authority.Proposal,kai.Error) {
    w:=proposal_body(repo,n,id)
    kai.write_value(&w,verdict)
    kai.write_sized(&w,body)
    return proposal_result(l,.Proposal_Review,repo,n,&w)
}

proposal_merge :: proc(l:^Session,repo:kai.Repo_Id,n:u32,id:u16) -> (authority.Proposal,kai.Error) {
    w:=proposal_body(repo,n,id)
    return proposal_result(l,.Proposal_Merge,repo,n,&w)
}

proposal_close :: proc(l:^Session,repo:kai.Repo_Id,n:u32,id:u16=0) -> (authority.Proposal,kai.Error) {
    w:=proposal_body(repo,n,id)
    return proposal_result(l,.Proposal_Close,repo,n,&w)
}
