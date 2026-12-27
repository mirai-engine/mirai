package remote

import "core:strings"
import "mirai:kai"

// A repository draft, kept until its TTL ends or the hub restarts.
Ephemeral_Ref :: struct {
    name:string,
    revision:kai.Revision,
    author:kai.Key,
    expires:i64, // Unix nanoseconds on the server
}

// Push the objects first with push. Only the author may renew or move a draft.
ephemeral_set :: proc(l:^Session,repo:kai.Repo_Id,name:string,
                      revision:kai.Revision,seconds:u32) -> kai.Error {
    if revision=={} || seconds==0 || seconds>kai.EPHEMERAL_SECONDS_MAX {return .Invalid_Argument}
    return ephemeral_write(l,repo,name,revision,seconds)
}

ephemeral_drop :: proc(l:^Session,repo:kai.Repo_Id,name:string) -> kai.Error {
    return ephemeral_write(l,repo,name,{},0)
}

@(private)
ephemeral_write :: proc(l:^Session,repo:kai.Repo_Id,name:string,
                        revision:kai.Revision,seconds:u32) -> kai.Error {
    if repo=={} || !kai.branch_name_valid(name) {return .Invalid_Argument}
    w:=body_make(repo)
    if seconds>0 {
        kai.write_value(&w,revision)
        kai.write_value(&w,u32le(seconds))
    }
    kai.write_sized(&w,name)
    answer:=send(l,seconds>0?.Ephemeral_Set:.Ephemeral_Drop,&w) or_return
    if len(answer)!=0 {return session_fail(l,.Corrupt)}
    return .None
}

// Results and their names live in the temporary allocator.
ephemeral_list :: proc(l:^Session,repo:kai.Repo_Id,name:="") -> (
    list:[]Ephemeral_Ref,error:kai.Error,
) {
    if repo=={} || name!="" && !kai.branch_name_valid(name) {
        return nil,.Invalid_Argument
    }
    w:=body_make(repo)
    kai.write_sized(&w,name)
    answer:=send(l,.Ephemeral_List,&w) or_return
    r:=kai.Reader{data=answer}
    n:=int(kai.read_value(&r,u16le))
    if n>kai.EPHEMERAL_MAX || name!="" && n>1 {return nil,session_fail(l,.Corrupt)}
    out,e:=make([]Ephemeral_Ref,n,context.temp_allocator)
    if e!=nil {return nil,.Out_Of_Memory}
    for &p,i in out {
        label:=kai.read_sized(&r)
        p.revision=kai.read_value(&r,kai.Revision)
        p.author=kai.read_value(&r,kai.Key)
        p.expires=i64(kai.read_value(&r,i64le))
        if r.short || !kai.branch_name_valid(label) || name!="" && label!=name ||
           i>0 && out[i-1].name>=label || p.revision=={} || p.author=={} || p.expires<=0 {
            return nil,session_fail(l,.Corrupt)
        }
        if p.name,e=strings.clone(label,context.temp_allocator);e!=nil {return nil,.Out_Of_Memory}
    }
    if r.short || r.at!=len(answer) {return nil,session_fail(l,.Corrupt)}
    return out,.None
}

ephemeral_get :: proc(l:^Session,repo:kai.Repo_Id,name:string) -> (
    ref:Ephemeral_Ref,error:kai.Error,
) {
    if name=="" {return {},.Invalid_Argument}
    list:=ephemeral_list(l,repo,name) or_return
    if len(list)==0 {return {},.Missing}
    return list[0],.None
}
