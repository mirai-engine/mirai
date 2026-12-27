package remote

import "mirai:kai"
import "mirai:kai/authority"

// The builds of a repository by commit, as authority.Artifact_Record says
// them. What they name is kept elsewhere: the server holds the records alone.

// Records a build of a commit the server has, for a writer of the repository
// or a token that writes the cache. by and created_at are the server's to say.
artifact_set :: proc(l:^Session,repo:kai.Repo_Id,x:authority.Artifact_Record) -> kai.Error {
    w:=body_make(repo)
    kai.write_value(&w,x.commit)
    kai.write_value(&w,x.digest)
    kai.write_value(&w,i64le(x.size))
    kai.write_value(&w,u16le(x.keep_count))
    kai.write_value(&w,u16le(x.keep_days))
    kai.write_sized(&w,x.platform)
    kai.write_sized(&w,x.label)
    _,e:=send(l,.Artifact_Set,&w)
    return e
}

// The builds there are, oldest first: of every commit, or of the commit, the
// platform and the label given. In allocator.
artifact_list :: proc(l:^Session,repo:kai.Repo_Id,commit:=kai.Revision{},platform:="",label:="",
                      allocator:=context.temp_allocator) -> (records:[]authority.Artifact_Record,error:kai.Error) {
    answer:=artifact_ask(l,.Artifact_List,repo,commit,platform,label) or_return
    // The texts of the records are in the bytes they are read from.
    kept,me:=make([]u8,len(answer),allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    copy(kept,answer)
    a,e:=authority.artifacts_of_bytes(kept,allocator)
    if e==.Out_Of_Memory {return nil,.Out_Of_Memory}
    if e!=.None {return nil,session_fail(l,.Corrupt)}
    for &x in a.records {
        if !authority.artifact_is(&x,commit,platform,label) {return nil,session_fail(l,.Corrupt)}
    }
    return a.records[:],.None
}

// Takes out the records of commit, all or those of a platform and a label.
artifact_drop :: proc(l:^Session,repo:kai.Repo_Id,commit:kai.Revision,platform:="",label:="") -> (dropped:int,error:kai.Error) {
    answer:=artifact_ask(l,.Artifact_Drop,repo,commit,platform,label) or_return
    if len(answer)!=2 {return 0,session_fail(l,.Corrupt)}
    r:=kai.Reader{data=answer}
    return int(kai.read_value(&r,u16le)),.None
}

@(private)
artifact_ask :: proc(l:^Session,kind:kai.Msg,repo:kai.Repo_Id,commit:kai.Revision,platform,label:string) -> ([]u8,kai.Error) {
    w:=body_make(repo)
    kai.write_value(&w,commit)
    kai.write_sized(&w,platform)
    kai.write_sized(&w,label)
    return send(l,kind,&w)
}

// What the server's last sweep of the team did (kai.Sweep_Stats): an admin's.
sweep_stats :: proc(l:^Session,team:kai.Team_Id) -> (stats:kai.Sweep_Stats,error:kai.Error) {
    w:=body_make(team)
    answer:=send(l,.Sweep_Stats,&w) or_return
    r:=kai.Reader{data=answer}
    stats=kai.read_value(&r,kai.Sweep_Stats)
    if r.short || r.at!=len(answer) || stats.reason>max(type_of(stats.reason)) {return {},session_fail(l,.Corrupt)}
    return
}
