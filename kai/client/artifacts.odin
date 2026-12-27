package client

import "core:os"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/blake3"

// The builds of a repository's commits its server lists (authority.Artifact_Record):
// a record says what a commit became and where to check it, and holds no bytes.

Artifact_View :: struct {
    commit:string,            // its id as shown; the start of the revision while its history is not here
    revision:vcs.Revision,
    platform,label:string,
    digest:string,            // BLAKE3 of the bytes, in hex
    size:i64,
    by:string,                // person@device, as the team names that machine
    at:i64,                   // ns since the Unix epoch
    keep_count,keep_days:u16, // 0: any number, and for ever
}

// Asks the server of the workspace's repository.
@(private="file")
project_connect :: proc(p:^Project,t:^remote.Machine,se:^remote.Session,cancel:^bool) -> (l:remote.Link,error:vcs.Error) {
    l=project_of(p,t) or_return
    return l,repo_connect(t,l,se,cancel)
}

// The builds recorded of the commit text names ("": of every commit) for
// platform and label ("": any), in the order they were made.
artifacts :: proc(p:^Project,t:^remote.Machine,commit,platform,label:string,out:^[dynamic]Artifact_View,allocator:=context.temp_allocator,cancel:^bool=nil) -> vcs.Error {
    of:vcs.Revision
    if commit!="" {of=revision_resolve(p,t,commit) or_return}
    se:remote.Session
    l:=project_connect(p,t,&se,cancel) or_return
    defer remote.session_close(&se)
    records,e:=remote.artifact_list(&se,l.repo,of,platform,label,context.temp_allocator)
    if e!=.None {return remote.machine_said(t,&se,e)}
    o:=repo_directory(t,l.repo)
    for &x in records {
        v:=Artifact_View{revision=x.commit,size=x.size,at=x.created_at,keep_count=x.keep_count,keep_days=x.keep_days,digest=hex(x.digest[:],allocator)}
        v.commit,_=move_commit(p.workspace.repo.s,x.commit,allocator)
        v.platform=clone(x.platform,allocator) or_return
        v.label=clone(x.label,allocator) or_return
        v.by=clone(member_text(&o,x.by),allocator) or_return
        if _,ae:=append(out,v);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}

// Records the file at path as the build of the commit text names, in place of
// the one of its platform and label: its digest and size, never its bytes.
// The server has the commit first (a push or a backup sends it).
// keep_count, keep_days: how many of its platform and label stay, and how long (0: all, for ever).
artifact_record :: proc(p:^Project,t:^remote.Machine,commit,path,platform,label:string,keep_count,keep_days:u16,cancel:^bool=nil) -> (made:authority.Artifact_Record,error:vcs.Error) {
    made={platform=platform,label=label,keep_count=keep_count,keep_days=keep_days}
    made.commit=revision_resolve(p,t,commit) or_return
    read:bool
    if made.digest,made.size,read=file_digest(path);!read {
        t.why="the file of the build does not read: give the path of one this user may read"
        return made,.Io
    }
    se:remote.Session
    l:=project_connect(p,t,&se,cancel) or_return
    defer remote.session_close(&se)
    e:=remote.artifact_set(&se,l.repo,made)
    return made,remote.machine_said(t,&se,e)
}

// Forgets the build of a commit, platform and label.
artifact_drop :: proc(p:^Project,t:^remote.Machine,commit,platform,label:string,cancel:^bool=nil) -> (dropped:bool,error:vcs.Error) {
    of:=revision_resolve(p,t,commit) or_return
    se:remote.Session
    l:=project_connect(p,t,&se,cancel) or_return
    defer remote.session_close(&se)
    e:vcs.Error
    n:int
    n,e=remote.artifact_drop(&se,l.repo,of,platform,label)
    return n>0,remote.machine_said(t,&se,e)
}

@(private="file")
file_digest :: proc(path:string) -> (digest:[32]u8,size:i64,ok:bool) {
    file,oe:=os.open(path)
    if oe!=nil {return}
    defer os.close(file)
    PIECE :: 1<<20
    buffer:=make([]u8,PIECE,context.temp_allocator)
    h:blake3.Hasher
    blake3.init(&h)
    for {
        n,e:=os.read_at(file,buffer,size)
        blake3.update(&h,buffer[:n])
        size+=i64(n)
        if e==.EOF || (e==nil && n==0) {return transmute([32]u8)blake3.final(&h),size,true}
        if e!=nil {return}
    }
}

// What the last sweep of the stores of a team did, on its server: an admin's.
// at is zero when the server swept none since it started.
server_stats :: proc(t:^remote.Machine,team:vcs.Team_Id,cancel:^bool=nil) -> (stats:vcs.Sweep_Stats,error:vcs.Error) {
    se:remote.Session
    remote.machine_connect(t,&se,cancel) or_return
    defer remote.session_close(&se)
    e:vcs.Error
    stats,e=remote.sweep_stats(&se,team)
    return stats,remote.machine_said(t,&se,e)
}
